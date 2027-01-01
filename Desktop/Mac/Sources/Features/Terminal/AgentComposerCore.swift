import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Composer Attachments (Multi-Image, Annotated Image, Workspace/Local Files)

struct AgentComposerAttachment: Identifiable, Equatable {
    enum Kind: Equatable {
        case image(url: URL, annotationPrompt: String?)
        case file(url: URL, displayPath: String)
    }

    let id: UUID
    let kind: Kind

    init(id: UUID = UUID(), kind: Kind) {
        self.id = id
        self.kind = kind
    }

    var fileURL: URL {
        switch kind {
        case .image(let url, _), .file(let url, _):
            return url
        }
    }

    var displayName: String {
        switch kind {
        case .image(let url, _):
            return url.lastPathComponent
        case .file(_, let displayPath):
            return (displayPath as NSString).lastPathComponent
        }
    }

    var subtitle: String? {
        switch kind {
        case .image(_, let annotationPrompt):
            return annotationPrompt == nil ? nil : String(localized: "Annotated")
        case .file(_, let displayPath):
            let dir = (displayPath as NSString).deletingLastPathComponent
            return (dir.isEmpty || dir == ".") ? nil : dir
        }
    }

    var isImage: Bool {
        if case .image = kind { return true }
        return false
    }

    var isAnnotated: Bool {
        if case .image(_, let prompt) = kind {
            return prompt != nil
        }
        return false
    }
}

enum AgentComposerAttachmentStore {
    static let maxAttachments = 8

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "tiff", "tif", "bmp"
    ]

    static func isImageURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if imageExtensions.contains(ext) { return true }
        if let type = UTType(filenameExtension: ext) {
            return type.conforms(to: .image)
        }
        return false
    }

    static func relativeDisplayPath(for url: URL, workingDirectory: String?) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        guard let workingDirectory, !workingDirectory.isEmpty else { return path }
        let base = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path(percentEncoded: false)
        let prefix = base.hasSuffix("/") ? base : base + "/"
        if path.hasPrefix(prefix) {
            return String(path.dropFirst(prefix.count))
        }
        return path
    }

    static func attachment(for url: URL, workingDirectory: String?) -> AgentComposerAttachment {
        if isImageURL(url) {
            return AgentComposerAttachment(kind: .image(url: url, annotationPrompt: nil))
        }
        let rel = relativeDisplayPath(for: url, workingDirectory: workingDirectory)
        return AgentComposerAttachment(kind: .file(url: url, displayPath: rel))
    }

    /// Writes a pasted `NSImage` as a PNG into a managed temporary directory and
    /// prunes stale files older than 24 hours so disk usage stays bounded.
    nonisolated static func materializePastedImage(_ pngData: Data) -> URL? {
        guard !pngData.isEmpty else { return nil }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("adeck-composer-attachments", isDirectory: true)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            pruneExpiredFiles(in: dir, olderThan: 24 * 60 * 60)
            let name = "pasted-\(UUID().uuidString.prefix(8).lowercased()).png"
            let target = dir.appendingPathComponent(name)
            try pngData.write(to: target, options: .atomic)
            return target
        } catch {
            return nil
        }
    }

    nonisolated static func pngData(from pasteboard: NSPasteboard) -> Data? {
        if let data = pasteboard.data(forType: .png), !data.isEmpty {
            return data
        }
        if let tiff = pasteboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        if let items = pasteboard.pasteboardItems {
            for item in items {
                for type in item.types {
                    guard let ut = UTType(type.rawValue), ut.conforms(to: .image),
                          let raw = item.data(forType: type), !raw.isEmpty else { continue }
                    if ut == .png { return raw }
                    if let rep = NSBitmapImageRep(data: raw),
                       let png = rep.representation(using: .png, properties: [:]) {
                        return png
                    }
                    if let image = NSImage(data: raw),
                       let tiff = image.tiffRepresentation,
                       let rep = NSBitmapImageRep(data: tiff),
                       let png = rep.representation(using: .png, properties: [:]) {
                        return png
                    }
                }
            }
        }
        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        return nil
    }

    nonisolated static func resolveExistingFileURL(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        // Resolve macOS file-reference URLs (`file:///.file/id=...`) to POSIX paths
        // before testing existence so Finder/drag-and-drop file URLs never fail.
        let resolved = ((url as NSURL).filePathURL ?? url).standardizedFileURL
        return FileManager.default.fileExists(atPath: resolved.path(percentEncoded: false)) ? resolved : nil
    }

    nonisolated static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        var collected: [URL] = []
        var seen = Set<String>()

        func appendIfValid(_ candidate: URL) {
            guard let resolved = resolveExistingFileURL(candidate) else { return }
            let key = resolved.path(percentEncoded: false)
            if seen.insert(key).inserted {
                collected.append(resolved)
            }
        }

        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] {
            for url in urls {
                appendIfValid(url)
            }
        }

        if collected.isEmpty,
           let items = pasteboard.pasteboardItems {
            for item in items {
                if let raw = item.string(forType: .fileURL), let url = URL(string: raw) {
                    appendIfValid(url)
                }
            }
        }

        if collected.isEmpty,
           let filenames = pasteboard.propertyList(
               forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")
           ) as? [String] {
            for path in filenames where !path.isEmpty {
                appendIfValid(URL(fileURLWithPath: path))
            }
        }

        return collected
    }

    nonisolated static func hasDirectImageData(on pasteboard: NSPasteboard) -> Bool {
        if pasteboard.availableType(from: [.png, .tiff]) != nil {
            return true
        }
        if let items = pasteboard.pasteboardItems {
            for item in items {
                for type in item.types {
                    if let ut = UTType(type.rawValue), ut.conforms(to: .image) {
                        return true
                    }
                }
            }
        }
        return false
    }

    nonisolated static func canPasteAttachment(from pasteboard: NSPasteboard = .general) -> Bool {
        if AdeckImageClipboard.readPromptBundle(from: pasteboard) != nil {
            return true
        }
        if hasDirectImageData(on: pasteboard) {
            return true
        }
        if !fileURLs(from: pasteboard).isEmpty {
            return true
        }
        return AdeckImageClipboard.readRichTextWithImages(from: pasteboard) != nil
    }

    nonisolated static func pasteboardHasImage(_ pasteboard: NSPasteboard = .general) -> Bool {
        if let bundle = AdeckImageClipboard.readPromptBundle(from: pasteboard),
           bundle.fileURLs.contains(where: isImageURL) {
            return true
        }
        if hasDirectImageData(on: pasteboard) {
            return true
        }
        let urls = fileURLs(from: pasteboard)
        if urls.contains(where: isImageURL) {
            return true
        }
        return AdeckImageClipboard.readRichTextWithImages(from: pasteboard) != nil
    }

    enum PastePayload {
        case promptBundle(text: String, fileURLs: [URL], imagePNGs: [Data])
        case fileURLs([URL])
        case imagePNG(Data)
        case plainText
    }

    /// Resolves what `Cmd+V` in the composer should paste.
    ///
    /// Priority:
    /// 1. Adeck whole-message bundle (`dev.adeck.prompt-bundle`) copied from a
    ///    conversation turn (restores both clean prompt text and all attachments).
    /// 2. Local file URLs (Finder / chat apps copying files or cached images).
    /// 3. Native macOS rich text with embedded image attachments (`.rtfd` copied
    ///    from Apple Notes, TextEdit, Mail, or WeChat — excluding spreadsheets).
    /// 4. Direct clipboard image data (screenshots, Preview, Figma, Chrome/Safari/
    ///    Lark/WeChat "Copy Image"), including cases where apps also populate
    ///    `public.utf8-plain-text` with `\u{FFFC}`, an image filename, an image
    ///    URL, or an `<img>` placeholder — while preserving plain-text paste when
    ///    rich text or spreadsheet cells (`.rtf`/`.rtfd`/`.tabularText`) are copied.
    /// 5. Fallback to standard plain text paste.
    nonisolated static func preferredPastePayload(from pasteboard: NSPasteboard = .general) -> PastePayload {
        if let bundle = AdeckImageClipboard.readPromptBundle(from: pasteboard) {
            return .promptBundle(text: bundle.text, fileURLs: bundle.fileURLs, imagePNGs: [])
        }
        let urls = fileURLs(from: pasteboard)
        if !urls.isEmpty {
            return .fileURLs(urls)
        }
        if let rich = AdeckImageClipboard.readRichTextWithImages(from: pasteboard) {
            return .promptBundle(text: rich.text, fileURLs: [], imagePNGs: rich.imagePNGs)
        }
        if hasDirectImageData(on: pasteboard),
           shouldPreferImageOverPlainText(on: pasteboard),
           let png = pngData(from: pasteboard) {
            return .imagePNG(png)
        }
        return .plainText
    }

    nonisolated static func shouldPreferImageOverPlainText(on pasteboard: NSPasteboard) -> Bool {
        let raw = pasteboard.string(forType: .string) ?? ""
        let ignored = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\u{FFFC}\u{FEFF}\u{200B}\u{200C}\u{200D}"))
        let cleaned = raw.trimmingCharacters(in: ignored)
        if cleaned.isEmpty {
            return true
        }
        if pasteboard.availableType(from: [.rtf, .rtfd, .tabularText]) != nil {
            return false
        }
        return isLikelyImageCompanionText(cleaned)
    }

    nonisolated static func isLikelyImageCompanionText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n") else { return false }
        let lower = trimmed.lowercased()
        if lower == "[image]" || lower == "[图片]" || lower.hasPrefix("<img") {
            return true
        }
        let isImageURL = lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("data:image/")
        if isImageURL, !trimmed.contains(where: \.isWhitespace) {
            return true
        }
        if let dot = lower.lastIndex(of: ".") {
            let ext = String(lower[lower.index(after: dot)...])
            if imageExtensions.contains(ext) {
                return true
            }
        }
        return false
    }

    private nonisolated static func pruneExpiredFiles(in dir: URL, olderThan maxAge: TimeInterval) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-maxAge)
        guard let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for item in items {
            if let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               date < cutoff {
                try? fm.removeItem(at: item)
            }
        }
    }
}

enum AgentComposerAttachmentFormatter {
    static func composePrompt(
        text: String,
        attachments: [AgentComposerAttachment],
        workingDirectory: String?
    ) -> String {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !attachments.isEmpty else { return trimmedText }

        var parts: [String] = []
        if !trimmedText.isEmpty {
            parts.append(trimmedText)
        }

        var fileRefs: [String] = []
        var imageBlocks: [String] = []

        for attachment in attachments {
            switch attachment.kind {
            case .file(let url, let displayPath):
                let candidate = displayPath.isEmpty
                    ? AgentComposerAttachmentStore.relativeDisplayPath(for: url, workingDirectory: workingDirectory)
                    : displayPath
                let ref = candidate.contains(" ") ? "@\"\(candidate)\"" : "@\(candidate)"
                fileRefs.append(ref)

            case .image(let url, let annotationPrompt):
                if let annotationPrompt, !annotationPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    imageBlocks.append(annotationPrompt)
                } else {
                    imageBlocks.append(
                        String(
                            format: String(localized: "Attached image: %@"),
                            url.path(percentEncoded: false)
                        )
                    )
                }
            }
        }

        if !fileRefs.isEmpty {
            parts.append(fileRefs.joined(separator: " "))
        }
        parts.append(contentsOf: imageBlocks)

        if trimmedText.isEmpty && fileRefs.isEmpty && imageBlocks.count == attachments.count {
            let hasOnlyPlainImages = attachments.allSatisfy { $0.isImage && !$0.isAnnotated }
            if hasOnlyPlainImages {
                parts.insert(String(localized: "Please inspect the attached image."), at: 0)
            }
        }

        return parts.joined(separator: "\n\n")
    }
}

// MARK: - Inline Trigger Parser (@ Files, / Slash Commands, $ Skills)

enum AgentComposerTrigger: Equatable {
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

enum AgentComposerTriggerParser {
    /// Detects an active inline trigger (`@`, `/`, or `$`) immediately preceding
    /// `caretUTF16` in `text`, respecting word boundaries so emails and URLs never trigger.
    static func detect(
        in text: String,
        caretUTF16: Int,
        skillPrefix: String?
    ) -> AgentComposerTrigger? {
        let nsText = text as NSString
        let clampedCaret = min(max(0, caretUTF16), nsText.length)
        guard clampedCaret > 0 else { return nil }

        // Scan backward to the nearest whitespace or newline.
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
            // Reject paths or weird tokens containing quotes
            if query.contains("\"") { return nil }
            return .fileMention(range: tokenRange, query: query)

        case 0x2F: // '/'
            // Slash commands trigger at start of input or start of a line, or right after whitespace
            // when the query has no additional slashes (so `/usr/bin` paths do not trigger).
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
        trigger: AgentComposerTrigger,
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

// MARK: - Built-in Slash Commands & Autocomplete Item

struct AgentComposerSlashCommand: Identifiable, Hashable {
    let id: String
    let name: String
    let description: String
    let insertsSpace: Bool

    init(name: String, description: String, insertsSpace: Bool = true) {
        self.id = name
        self.name = name
        self.description = description
        self.insertsSpace = insertsSpace
    }

    static func defaults(for agentID: String) -> [AgentComposerSlashCommand] {
        let normalized = AgentLiveModelCatalogLoader.normalizedID(agentID)
        switch normalized {
        case "agy", "google-antigravity", "antigravity-cli", "googleantigravity":
            return [
                AgentComposerSlashCommand(name: "plan", description: String(localized: "Switch to Plan mode"), insertsSpace: true),
                AgentComposerSlashCommand(name: "grill-me", description: String(localized: "Interview you to align on a plan before starting"), insertsSpace: true),
                AgentComposerSlashCommand(name: "goal", description: String(localized: "Run autonomously until the goal is verified complete"), insertsSpace: true),
                AgentComposerSlashCommand(name: "model", description: String(localized: "Switch active model"), insertsSpace: true),
                AgentComposerSlashCommand(name: "effort", description: String(localized: "Set reasoning effort (low/medium/high/xhigh/max)"), insertsSpace: true),
                AgentComposerSlashCommand(name: "compact", description: String(localized: "Compact conversation context"), insertsSpace: false),
                AgentComposerSlashCommand(name: "clear", description: String(localized: "Start a fresh conversation"), insertsSpace: false),
                AgentComposerSlashCommand(name: "usage", description: String(localized: "Show model quota usage"), insertsSpace: false),
                AgentComposerSlashCommand(name: "context", description: String(localized: "Show context usage breakdown"), insertsSpace: false),
                AgentComposerSlashCommand(name: "boost", description: String(localized: "Run multi-agent deep reasoning loop"), insertsSpace: true),
                AgentComposerSlashCommand(name: "teamwork", description: String(localized: "Launch collaborative multi-agent team"), insertsSpace: true),
                AgentComposerSlashCommand(name: "swarm", description: String(localized: "Run a swarm of workers on a shared board"), insertsSpace: true),
                AgentComposerSlashCommand(name: "browser", description: String(localized: "Delegate web browsing or UI checks to browser agent"), insertsSpace: true),
                AgentComposerSlashCommand(name: "schedule", description: String(localized: "Set a one-shot timer or recurring schedule"), insertsSpace: true),
                AgentComposerSlashCommand(name: "learn", description: String(localized: "Capture session lessons as persistent rules or skills"), insertsSpace: true),
                AgentComposerSlashCommand(name: "btw", description: String(localized: "Ask a side question without interrupting the turn"), insertsSpace: true),
                AgentComposerSlashCommand(name: "fork", description: String(localized: "Branch the current conversation into a new session"), insertsSpace: false),
                AgentComposerSlashCommand(name: "rewind", description: String(localized: "Roll back conversation history to a previous message"), insertsSpace: false),
                AgentComposerSlashCommand(name: "diff", description: String(localized: "Show Git diff summary"), insertsSpace: false),
                AgentComposerSlashCommand(name: "permissions", description: String(localized: "Configure tool permissions"), insertsSpace: false),
                AgentComposerSlashCommand(name: "artifact", description: String(localized: "Open the Artifact Review panel"), insertsSpace: false),
                AgentComposerSlashCommand(name: "agents", description: String(localized: "Manage custom agents and background subagents"), insertsSpace: false),
                AgentComposerSlashCommand(name: "skills", description: String(localized: "Browse or reload loaded skills"), insertsSpace: false),
                AgentComposerSlashCommand(name: "tasks", description: String(localized: "Monitor background tasks and logs"), insertsSpace: false),
                AgentComposerSlashCommand(name: "mcp", description: String(localized: "Manage MCP servers and tools"), insertsSpace: false),
                AgentComposerSlashCommand(name: "hooks", description: String(localized: "Browse active lifecycle hooks"), insertsSpace: false),
                AgentComposerSlashCommand(name: "plugin", description: String(localized: "Manage plugins"), insertsSpace: true),
                AgentComposerSlashCommand(name: "rename", description: String(localized: "Rename the current conversation"), insertsSpace: true),
                AgentComposerSlashCommand(name: "copy", description: String(localized: "Copy the last agent response"), insertsSpace: false),
                AgentComposerSlashCommand(name: "config", description: String(localized: "Open Settings overlay"), insertsSpace: false),
                AgentComposerSlashCommand(name: "help", description: String(localized: "Show commands and keyboard shortcuts"), insertsSpace: false),
            ]
        default:
            break
        }

        var list: [AgentComposerSlashCommand] = [
            AgentComposerSlashCommand(name: "plan", description: String(localized: "Switch to Plan mode"), insertsSpace: true),
            AgentComposerSlashCommand(name: "model", description: String(localized: "Switch active model"), insertsSpace: true),
            AgentComposerSlashCommand(name: "compact", description: String(localized: "Compact conversation context"), insertsSpace: false),
            AgentComposerSlashCommand(name: "clear", description: String(localized: "Start a fresh conversation"), insertsSpace: false),
            AgentComposerSlashCommand(name: "status", description: String(localized: "Show session status and usage"), insertsSpace: false),
        ]
        switch normalized {
        case "codex":
            list.insert(AgentComposerSlashCommand(name: "permissions", description: String(localized: "Configure sandbox & approval permissions"), insertsSpace: false), at: 2)
            list.insert(AgentComposerSlashCommand(name: "review", description: String(localized: "Review current working-tree changes"), insertsSpace: true), at: 3)
            list.append(AgentComposerSlashCommand(name: "diff", description: String(localized: "Show Git diff summary"), insertsSpace: false))
        case "claude":
            list.insert(AgentComposerSlashCommand(name: "effort", description: String(localized: "Set reasoning effort (low/medium/high/max)"), insertsSpace: true), at: 2)
            list.append(AgentComposerSlashCommand(name: "cost", description: String(localized: "Show token usage and cost"), insertsSpace: false))
            list.append(AgentComposerSlashCommand(name: "review", description: String(localized: "Review code changes"), insertsSpace: true))
        case "traecli", "traex":
            list.insert(AgentComposerSlashCommand(name: "permissions", description: String(localized: "Set permission mode (default/auto/full-access/read-only)"), insertsSpace: true), at: 2)
            list.append(AgentComposerSlashCommand(name: "review", description: String(localized: "Review code changes"), insertsSpace: true))
        default:
            break
        }
        return list
    }

    /// Scores a slash command or skill candidate against a lowercased query.
    /// Returns `nil` when there is no match; higher scores rank first.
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

struct AgentComposerBotMention: Identifiable, Equatable, Hashable, Sendable {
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

    init(profile: VaultAgentProfile) {
        let trimmedName = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let handle = trimmedName.isEmpty ? profile.id : trimmedName
        let trimmedTitle = profile.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDesc = profile.description.trimmingCharacters(in: .whitespacesAndNewlines)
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

    static func search(
        query: String,
        in bots: [AgentComposerBotMention],
        limit: Int = 8
    ) -> [AgentComposerBotMention] {
        guard !bots.isEmpty, limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty {
            return Array(bots.prefix(limit))
        }
        var scored: [(score: Int, order: Int, bot: AgentComposerBotMention)] = []
        for (idx, bot) in bots.enumerated() {
            let candidates = [bot.handle, bot.id, bot.title]
            var bestScore: Int?
            for candidate in candidates {
                if let score = AgentComposerSlashCommand.matchScore(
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

struct AgentComposerCompletionItem: Identifiable, Equatable {
    enum Kind: Equatable {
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

// MARK: - Bounded Async Workspace File Indexer

actor AgentWorkspaceFileIndex {
    static let shared = AgentWorkspaceFileIndex()

    private struct CacheEntry {
        let files: [String]
        let fetchedAt: Date
    }

    private var cache: [String: CacheEntry] = [:]
    private let ttl: TimeInterval = 30
    private let maxFiles = 4_000
    private let maxCachedWorkspaces = 16

    private static let ignoredDirs: Set<String> = [
        ".git", "node_modules", "target", ".build", "DerivedData",
        ".zig-cache", "zig-out", ".venv", "__pycache__", "Pods",
        ".next", "dist", "build", ".gradle", ".idea"
    ]

    func files(for workingDirectory: String) -> [String] {
        let normalized = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path(percentEncoded: false)
        if let entry = cache[normalized], Date().timeIntervalSince(entry.fetchedAt) < ttl {
            return entry.files
        }
        let discovered = Self.scanWorkspace(at: normalized, maxFiles: maxFiles)
        if cache.count >= maxCachedWorkspaces,
           let oldestKey = cache.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
            cache.removeValue(forKey: oldestKey)
        }
        cache[normalized] = CacheEntry(files: discovered, fetchedAt: Date())
        return discovered
    }

    static func search(query: String, in files: [String], limit: Int = 12) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty {
            return Array(files.prefix(limit))
        }

        var scored: [(score: Int, path: String)] = []
        scored.reserveCapacity(min(files.count, 256))

        for path in files {
            let lower = path.lowercased()
            let base = (lower as NSString).lastPathComponent
            if base == trimmed {
                scored.append((1000, path))
            } else if base.hasPrefix(trimmed) {
                scored.append((800 - base.count, path))
            } else if base.contains(trimmed) {
                scored.append((600 - base.count, path))
            } else if lower.contains(trimmed) {
                scored.append((400 - path.count, path))
            } else if let fuzzy = fuzzySubsequenceScore(query: trimmed, target: lower) {
                scored.append((200 + fuzzy, path))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.path.count < rhs.path.count
        }
        return scored.prefix(limit).map(\.path)
    }

    private static func fuzzySubsequenceScore(query: String, target: String) -> Int? {
        var qIdx = query.startIndex
        var score = 0
        var prevMatch = false
        for ch in target {
            if ch == query[qIdx] {
                score += prevMatch ? 6 : 2
                prevMatch = true
                qIdx = query.index(after: qIdx)
                if qIdx == query.endIndex {
                    return score - target.count / 4
                }
            } else {
                prevMatch = false
            }
        }
        return nil
    }

    private static func scanWorkspace(at path: String, maxFiles: Int) -> [String] {
        if let gitFiles = runGitListFiles(at: path, maxFiles: maxFiles), !gitFiles.isEmpty {
            return gitFiles
        }
        return walkDirectory(at: path, maxFiles: maxFiles)
    }

    private static func runGitListFiles(at path: String, maxFiles: Int) -> [String]? {
        let gitDir = URL(fileURLWithPath: path).appendingPathComponent(".git")
        guard FileManager.default.fileExists(atPath: gitDir.path(percentEncoded: false)) else {
            return nil
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", path, "ls-files", "--cached", "--others", "--exclude-standard"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else { return nil }
        var out: [String] = []
        out.reserveCapacity(min(512, maxFiles))
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            out.append(String(line))
            if out.count >= maxFiles { break }
        }
        return out
    }

    private static func walkDirectory(at path: String, maxFiles: Int) -> [String] {
        let rootURL = URL(fileURLWithPath: path, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsPackageDescendants]
        ) else { return [] }

        let prefix = path.hasSuffix("/") ? path : path + "/"
        var out: [String] = []
        while let url = enumerator.nextObject() as? URL {
            let name = url.lastPathComponent
            if let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory, isDir {
                if ignoredDirs.contains(name) || name.hasPrefix(".") {
                    enumerator.skipDescendants()
                }
                continue
            }
            let full = url.path(percentEncoded: false)
            let rel = full.hasPrefix(prefix) ? String(full.dropFirst(prefix.count)) : name
            out.append(rel)
            if out.count >= maxFiles { break }
        }
        return out
    }
}

// MARK: - Follow-Up Queue, Prompt History, & Per-Session Draft Persistence

struct AgentComposerQueuedItem: Identifiable, Equatable {
    let id: UUID
    let text: String
    let attachments: [AgentComposerAttachment]
    let createdAt: Date

    init(
        id: UUID = UUID(),
        text: String,
        attachments: [AgentComposerAttachment] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.attachments = attachments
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
                format: String(localized: "%lld attachment(s)"),
                Int64(attachments.count)
            )
        }
        return ""
    }
}

/// Manages `↑` / `↓` prompt history browsing while preserving any unsent live draft.
struct AgentComposerHistoryNavigator: Equatable {
    private(set) var index: Int?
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
final class AgentComposerSessionStateStore: ObservableObject {
    static let shared = AgentComposerSessionStateStore()

    static let maxSessions = 64
    static let maxHistoryPerSession = 50
    static let maxQueuedPerSession = 16

    struct SessionState: Equatable {
        var draftText: String = ""
        var attachments: [AgentComposerAttachment] = []
        var queuedMessages: [AgentComposerQueuedItem] = []
        var promptHistory: [String] = []
        var lastTouched: Date = Date()
    }

    @Published private var states: [String: SessionState] = [:]

    private init() {}

    static func key(agentID: String, sessionID: String) -> String {
        "\(AgentLiveModelCatalogLoader.normalizedID(agentID))::\(sessionID)"
    }

    func state(agentID: String, sessionID: String) -> SessionState {
        states[Self.key(agentID: agentID, sessionID: sessionID)] ?? SessionState()
    }

    func update(agentID: String, sessionID: String, _ mutate: (inout SessionState) -> Void) {
        let key = Self.key(agentID: agentID, sessionID: sessionID)
        var entry = states[key] ?? SessionState()
        mutate(&entry)
        entry.lastTouched = Date()
        states[key] = entry
        evictIfNeeded(keeping: key)
    }

    func setDraft(_ text: String, agentID: String, sessionID: String) {
        update(agentID: agentID, sessionID: sessionID) { state in
            if state.draftText != text {
                state.draftText = text
            }
        }
    }

    func setAttachments(_ attachments: [AgentComposerAttachment], agentID: String, sessionID: String) {
        update(agentID: agentID, sessionID: sessionID) { state in
            state.attachments = Array(attachments.prefix(AgentComposerAttachmentStore.maxAttachments))
        }
    }

    func recordSentPrompt(_ text: String, agentID: String, sessionID: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update(agentID: agentID, sessionID: sessionID) { state in
            if state.promptHistory.last != trimmed {
                state.promptHistory.append(trimmed)
                if state.promptHistory.count > Self.maxHistoryPerSession {
                    state.promptHistory.removeFirst(state.promptHistory.count - Self.maxHistoryPerSession)
                }
            }
        }
    }

    @discardableResult
    func enqueueFollowUp(
        text: String,
        attachments: [AgentComposerAttachment],
        agentID: String,
        sessionID: String
    ) -> AgentComposerQueuedItem? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return nil }
        let current = state(agentID: agentID, sessionID: sessionID)
        guard current.queuedMessages.count < Self.maxQueuedPerSession else { return nil }
        let item = AgentComposerQueuedItem(text: trimmed, attachments: attachments)
        update(agentID: agentID, sessionID: sessionID) { state in
            state.queuedMessages.append(item)
        }
        return item
    }

    func popNextQueued(agentID: String, sessionID: String) -> AgentComposerQueuedItem? {
        let key = Self.key(agentID: agentID, sessionID: sessionID)
        guard var entry = states[key], !entry.queuedMessages.isEmpty else { return nil }
        let first = entry.queuedMessages.removeFirst()
        entry.lastTouched = Date()
        states[key] = entry
        return first
    }

    func removeQueued(id: UUID, agentID: String, sessionID: String) -> AgentComposerQueuedItem? {
        let key = Self.key(agentID: agentID, sessionID: sessionID)
        guard var entry = states[key],
              let idx = entry.queuedMessages.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = entry.queuedMessages.remove(at: idx)
        entry.lastTouched = Date()
        states[key] = entry
        return removed
    }

    private func evictIfNeeded(keeping activeKey: String) {
        guard states.count > Self.maxSessions else { return }
        let removable = states
            .filter { $0.key != activeKey && $0.value.queuedMessages.isEmpty }
            .sorted { $0.value.lastTouched < $1.value.lastTouched }
        for (k, _) in removable {
            states.removeValue(forKey: k)
            if states.count <= Self.maxSessions { break }
        }
    }
}
