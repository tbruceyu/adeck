import Foundation

/// Scroll geometry reported by `WincConversationView` so host surfaces can drive
/// follow-to-bottom state and floating scroll pills from one canonical source.
struct WincConversationScrollMetrics: Equatable, Sendable {
    let contentOffsetY: CGFloat
    let contentHeight: CGFloat
    let viewportHeight: CGFloat
}

/// Interactive action emitted by the native Winc conversation surface.
enum WincConversationAction: Equatable, Sendable {
    case loadEarlier
    case togglePromptExpand(turnID: String)
    case copyPrompt(turnID: String)
    case copyPromptTextOnly(turnID: String)
    case steerPrompt(turnID: String)
    case openImage(turnID: String, attachmentID: String)
    case copyImage(turnID: String, attachmentID: String)
    case annotateImage(turnID: String, attachmentID: String)
    case toggleMessageExpand(turnID: String, blockID: String)
    case toggleToolGroup(turnID: String, groupID: String)
    case toggleToolStep(turnID: String, toolID: String)
    case openDiff(turnID: String, diffID: String)
    case toggleDiffCard(turnID: String)
    case openSubagent(turnID: String, subagentID: String)
    case openSubagentDiff(turnID: String, subagentID: String)
    case openTurnSubagentsDiff(turnID: String)
    case toggleSubagentsCard(turnID: String)
    case toggleChecklistCard(turnID: String)
    case copyChecklistMarkdown(turnID: String)
    case copyChecklistStep(turnID: String, stepIndex: Int)
    case openFile(path: String)
    case openURL(url: String)
    case copiedText(text: String)

    static func parse(kind: WincActionKind, payload: String) -> Self? {
        switch kind {
        case WINC_ACTION_OPEN_URL:
            return .openURL(url: payload)
        case WINC_ACTION_OPEN_FILE:
            return .openFile(path: payload)
        case WINC_ACTION_COPIED_TEXT:
            return .copiedText(text: payload)
        case WINC_ACTION_CONV_ACTION:
            let parts = payload.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard let tag = parts.first else { return nil }
            switch tag {
            case "load_earlier":
                return .loadEarlier
            case "toggle_prompt_expand" where parts.count >= 2:
                return .togglePromptExpand(turnID: parts[1])
            case "copy_prompt" where parts.count >= 2:
                return .copyPrompt(turnID: parts[1])
            case "steer_prompt" where parts.count >= 2:
                return .steerPrompt(turnID: parts[1])
            case "open_image" where parts.count >= 3:
                return .openImage(turnID: parts[1], attachmentID: parts[2])
            case "toggle_message_expand" where parts.count >= 3:
                return .toggleMessageExpand(turnID: parts[1], blockID: parts[2])
            case "toggle_tool_group" where parts.count >= 3:
                return .toggleToolGroup(turnID: parts[1], groupID: parts[2])
            case "toggle_tool_step" where parts.count >= 3:
                return .toggleToolStep(turnID: parts[1], toolID: parts[2])
            case "open_diff" where parts.count >= 3:
                return .openDiff(turnID: parts[1], diffID: parts[2])
            case "toggle_diff_card" where parts.count >= 2:
                return .toggleDiffCard(turnID: parts[1])
            case "open_subagent" where parts.count >= 3:
                return .openSubagent(turnID: parts[1], subagentID: parts[2])
            case "open_subagent_diff" where parts.count >= 3:
                return .openSubagentDiff(turnID: parts[1], subagentID: parts[2])
            case "open_turn_subagents_diff" where parts.count >= 2:
                return .openTurnSubagentsDiff(turnID: parts[1])
            case "toggle_subagents_card" where parts.count >= 2:
                return .toggleSubagentsCard(turnID: parts[1])
            case "toggle_checklist_card" where parts.count >= 2:
                return .toggleChecklistCard(turnID: parts[1])
            default:
                return nil
            }
        default:
            return nil
        }
    }
}

/// Element under the pointer when opening a right-click context menu.
enum WincConversationContextTarget: Equatable, Sendable {
    case link(url: String)
    case codeBlock(turnID: String, blockID: String, code: String)
    case prompt(turnID: String)
    case image(turnID: String, attachmentID: String)
    case fileAttachment(turnID: String, attachmentID: String)
    case assistant(turnID: String, blockID: String)
    case toolGroup(turnID: String, groupID: String)
    case toolStep(turnID: String, toolID: String)
    case diffFile(turnID: String, diffID: String)
    case subagentRun(turnID: String, subagentID: String)
    case checklist(turnID: String)
    case checklistStep(turnID: String, stepIndex: Int)
    case canvas

    static func parse(_ raw: String?, hoveredCode: String?) -> Self {
        guard let raw, !raw.isEmpty else { return .canvas }
        let parts = raw.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard let tag = parts.first else { return .canvas }
        switch tag {
        case "link" where parts.count >= 2:
            return .link(url: parts[1])
        case "code_block" where parts.count >= 3:
            return .codeBlock(turnID: parts[1], blockID: parts[2], code: hoveredCode ?? "")
        case "prompt" where parts.count >= 2:
            return .prompt(turnID: parts[1])
        case "image" where parts.count >= 3:
            return .image(turnID: parts[1], attachmentID: parts[2])
        case "file_attachment" where parts.count >= 3:
            return .fileAttachment(turnID: parts[1], attachmentID: parts[2])
        case "assistant" where parts.count >= 3:
            return .assistant(turnID: parts[1], blockID: parts[2])
        case "tool_group" where parts.count >= 3:
            return .toolGroup(turnID: parts[1], groupID: parts[2])
        case "tool_step" where parts.count >= 3:
            return .toolStep(turnID: parts[1], toolID: parts[2])
        case "diff_file" where parts.count >= 3:
            return .diffFile(turnID: parts[1], diffID: parts[2])
        case "subagent_run" where parts.count >= 3:
            return .subagentRun(turnID: parts[1], subagentID: parts[2])
        case "checklist" where parts.count >= 2:
            return .checklist(turnID: parts[1])
        case "checklist_step" where parts.count >= 3:
            if let idx = Int(parts[2]) {
                return .checklistStep(turnID: parts[1], stepIndex: idx)
            }
            return .checklist(turnID: parts[1])
        default:
            return .canvas
        }
    }
}

// MARK: - Conversation Document & Items (Encoded to Rust WCV1 Binary Wire)

struct WincConversationAttachment: Equatable, Sendable {
    let id: String
    let ordinal: UInt32
    let path: String
    let label: String
}

struct WincConversationFileAttachment: Equatable, Sendable {
    let id: String
    let path: String
    let name: String
    let subtitle: String
    let isDirectory: Bool
}

struct WincConversationToolStep: Equatable, Sendable {
    enum Category: UInt8, Sendable {
        case command = 0
        case read = 1
        case search = 2
        case edit = 3
        case other = 4
        case thinking = 5
    }

    enum Status: UInt8, Sendable {
        case completed = 0
        case running = 1
        case failed = 2
    }

    let id: String
    let category: Category
    let status: Status
    let title: String
    let subtitle: String
    let previewPath: String
    let isExpanded: Bool
    let inputLabel: String
    let inputText: String
    let outputLabel: String
    let outputText: String
    let emptyOutputLabel: String
}

struct WincConversationChangedFile: Equatable, Sendable {
    let diffID: String
    let fileName: String
    let parentDir: String
    let fullPath: String
    let previewPath: String
    let extBadge: String
    let badgeRGB: UInt32
    let isDeleted: Bool
    let deletedLabel: String
    let additions: UInt32
    let deletions: UInt32

    static func badge(for fileName: String, isDark: Bool) -> (label: String, rgb: UInt32) {
        let lower = fileName.lowercased()
        let pick: (UInt32, UInt32) -> UInt32 = { dark, light in isDark ? dark : light }

        // Match `WincFileTypeIcon` exact filenames first.
        if lower == "dockerfile" || lower.hasPrefix("dockerfile.") || lower.hasSuffix(".dockerfile") || lower == ".dockerignore" {
            return ("sym:box", pick(0x5AA9E6, 0x1D63B8))
        }
        if lower.hasPrefix(".git") || lower == ".mailmap" {
            return ("sym:git", pick(0xF0806A, 0xC4442E))
        }
        if lower.hasSuffix(".lock") || lower == "package-lock.json" || lower == "go.sum" || lower == "package.resolved" {
            return ("sym:lock", pick(0x80858F, 0x8A8F99))
        }
        if lower == "package.json" || lower == "cargo.toml" || lower == "go.mod" || lower == "package.swift" || lower == "pyproject.toml" || lower == "podfile" {
            let color: UInt32 = switch lower {
            case "cargo.toml": pick(0xE79A6C, 0xB4551E)
            case "go.mod": pick(0x6CC4DC, 0x1C7F99)
            case "package.swift": pick(0xF0845E, 0xC4441E)
            case "pyproject.toml": pick(0x6CA6E0, 0x2F6FB0)
            default: pick(0xE57373, 0xC03A3A)
            }
            return ("sym:box", color)
        }
        if lower == "makefile" || lower == "justfile" || lower == "cmakelists.txt" || lower == "gradlew" {
            return ("sym:terminal", pick(0x8CCB84, 0x3D7F35))
        }

        let ext = (lower as NSString).pathExtension
        switch ext {
        case "swift":
            return ("SW", pick(0xF0845E, 0xC4441E))
        case "kt", "kts":
            return ("KT", pick(0xB38BE6, 0x7246B5))
        case "rs":
            return ("RS", pick(0xE79A6C, 0xB4551E))
        case "py", "pyi", "ipynb":
            return ("PY", pick(0x6CA6E0, 0x2F6FB0))
        case "js", "mjs", "cjs":
            return ("JS", pick(0xE6C35C, 0x9A7A0E))
        case "jsx":
            return ("JS", pick(0x61D0EC, 0x0E8AA8))
        case "ts", "mts", "cts":
            return ("TS", pick(0x6C9FE0, 0x2D62B0))
        case "tsx":
            return ("TS", pick(0x61D0EC, 0x0E8AA8))
        case "go":
            return ("GO", pick(0x6CC4DC, 0x1C7F99))
        case "c", "h":
            return ("C", pick(0x8FA6D6, 0x4A65A0))
        case "cpp", "cc", "hpp", "cxx", "mm", "m":
            return ("C++", pick(0x8FA6D6, 0x4A65A0))
        case "cs":
            return ("C#", pick(0x9B8BE0, 0x5A47B0))
        case "rb", "erb", "gemspec":
            return ("RB", pick(0xE57373, 0xB23A3A))
        case "java":
            return ("JV", pick(0xE08C5A, 0xA9521D))
        case "zig":
            return ("ZG", pick(0xE0BD6A, 0x93700F))
        case "xml", "html", "htm", "xhtml", "plist", "xib", "storyboard", "vue", "svelte", "svg":
            return ("sym:code", pick(0xE68C66, 0xB04F24))
        case "css", "scss", "less", "sass":
            return ("sym:code", pick(0x72A8E0, 0x2F68A8))
        case "json", "jsonc", "xcstrings", "arb":
            return ("sym:braces", pick(0xE0BD6A, 0x93700F))
        case "yml", "yaml", "toml", "ini", "conf", "cfg", "properties", "env":
            return ("sym:sliders", pick(0xD89A6A, 0x9A5A25))
        case "sh", "bash", "zsh", "fish":
            return ("sym:terminal", pick(0x8CCB84, 0x3D7F35))
        case "md", "markdown", "mdx":
            return ("MD", pick(0x8FB3D9, 0x44709E))
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "icns", "ico", "tiff", "bmp":
            return ("sym:photo", pick(0x7CC38A, 0x2E8540))
        case "pdf", "doc", "docx", "epub", "rtf":
            return ("sym:doc_text", pick(0xE57373, 0xB23A3A))
        case "csv", "tsv", "xlsx", "xls":
            return ("sym:table", pick(0x5CC6B8, 0x16806F))
        case "sql":
            return ("sym:db", pick(0xE0BD6A, 0x93700F))
        case "gradle", "groovy", "scala", "proto":
            return ("sym:code", pick(0xB38BE6, 0x7246B5))
        case "txt", "log":
            return ("sym:doc_text", pick(0x8FB3D9, 0x44709E))
        default:
            return ("sym:doc", pick(0x9AA0AA, 0x6B707A))
        }
    }
}

struct WincConversationSubagentRun: Equatable, Sendable {
    enum Status: UInt8, Sendable {
        case completed = 0
        case running = 1
        case stopped = 2
        case failed = 3
    }

    let subagentID: String
    let status: Status
    let displayName: String
    let description: String
    let duration: String
    let fileCount: UInt32
    let filesLabel: String
    let additions: UInt32
    let deletions: UInt32
    let canOpen: Bool
}

struct WincConversationChecklistStep: Equatable, Sendable {
    enum Status: UInt8, Sendable {
        case pending = 0
        case inProgress = 1
        case completed = 2
        case failed = 3
        case skipped = 4
    }

    let title: String
    let status: Status
}

enum WincConversationItemPayload: Equatable, Sendable {
    case loadEarlierBanner(label: String, loading: Bool)
    case userBubble(
        text: String,
        copyText: String,
        timestamp: String,
        expandLabel: String,
        copied: Bool,
        attachments: [WincConversationAttachment],
        fileAttachments: [WincConversationFileAttachment] = [],
        steerLabel: String = ""
    )
    case assistantMarkdown(
        markdown: String,
        copyMarkdown: String,
        fontScale: Float,
        expandLabel: String,
        footerMeta: String
    )
    case toolGroup(
        summary: String,
        isRunning: Bool,
        isExpanded: Bool,
        steps: [WincConversationToolStep]
    )
    case changedFilesCard(
        title: String,
        additions: UInt32,
        deletions: UInt32,
        viewDiffLabel: String,
        footerToggleLabel: String,
        files: [WincConversationChangedFile]
    )
    case statusRow(kind: UInt8, text: String)
    case subagentsCard(
        title: String,
        runningLabel: String,
        filesSummary: String,
        additions: UInt32,
        deletions: UInt32,
        hasDiffStats: Bool,
        viewDiffLabel: String,
        footerToggleLabel: String,
        runs: [WincConversationSubagentRun]
    )
    case checklistCard(
        countLabel: String,
        summary: String,
        explanation: String,
        progress: Float,
        tone: UInt8,
        isRunning: Bool,
        isExpanded: Bool,
        steps: [WincConversationChecklistStep]
    )
}

struct WincConversationItem: Equatable, Sendable {
    let id: String
    let turnID: String
    let spacingTop: Float
    let payload: WincConversationItemPayload
}

struct WincConversationDocument: Equatable, Sendable {
    var baseDirectory: String?
    var maxColumnWidth: Float = 820
    var padX: Float = 28
    var padTop: Float = 22
    var padBottom: Float = 36
    var customBgRGB: UInt32?
    var items: [WincConversationItem]

    /// Encodes the conversation into Rust `winc-embed`'s zero-overhead `WCV1` binary format.
    func encodeWireData() -> Data {
        var writer = BinaryWriter(estimatedCapacity: max(256, items.count * 256))
        writer.writeRawBytes([0x57, 0x43, 0x56, 0x31]) // "WCV1"
        writer.writeString(baseDirectory ?? "")
        writer.writeFloat(maxColumnWidth)
        writer.writeFloat(padX)
        writer.writeFloat(padTop)
        writer.writeFloat(padBottom)
        if let rgb = customBgRGB {
            writer.writeBool(true)
            writer.writeUInt32(rgb)
        } else {
            writer.writeBool(false)
            writer.writeUInt32(0)
        }
        writer.writeUInt32(UInt32(items.count))

        for item in items {
            switch item.payload {
            case .loadEarlierBanner(let label, let loading):
                writer.writeUInt8(1)
                writer.writeString(item.id)
                writer.writeString(item.turnID)
                writer.writeFloat(item.spacingTop)
                writer.writeString(label)
                writer.writeBool(loading)

            case .userBubble(let text, let copyText, let timestamp, let expandLabel, let copied, let attachments, let fileAttachments, let steerLabel):
                writer.writeUInt8(2)
                writer.writeString(item.id)
                writer.writeString(item.turnID)
                writer.writeFloat(item.spacingTop)
                writer.writeString(text)
                writer.writeString(copyText)
                writer.writeString(timestamp)
                writer.writeString(expandLabel)
                writer.writeBool(copied)
                writer.writeUInt32(UInt32(attachments.count))
                for att in attachments {
                    writer.writeString(att.id)
                    writer.writeUInt32(att.ordinal)
                    writer.writeString(att.path)
                    writer.writeString(att.label)
                }
                writer.writeUInt32(UInt32(fileAttachments.count))
                for file in fileAttachments {
                    writer.writeString(file.id)
                    writer.writeString(file.path)
                    writer.writeString(file.name)
                    writer.writeString(file.subtitle)
                    writer.writeBool(file.isDirectory)
                }
                writer.writeString(steerLabel)

            case .assistantMarkdown(let markdown, let copyMarkdown, let fontScale, let expandLabel, let footerMeta):
                writer.writeUInt8(3)
                writer.writeString(item.id)
                writer.writeString(item.turnID)
                writer.writeFloat(item.spacingTop)
                writer.writeString(markdown)
                writer.writeString(copyMarkdown)
                writer.writeFloat(fontScale)
                writer.writeString(expandLabel)
                writer.writeString(footerMeta)

            case .toolGroup(let summary, let isRunning, let isExpanded, let steps):
                writer.writeUInt8(4)
                writer.writeString(item.id)
                writer.writeString(item.turnID)
                writer.writeFloat(item.spacingTop)
                writer.writeString(summary)
                writer.writeBool(isRunning)
                writer.writeBool(isExpanded)
                writer.writeUInt32(UInt32(steps.count))
                for step in steps {
                    writer.writeString(step.id)
                    writer.writeUInt8(step.category.rawValue)
                    writer.writeUInt8(step.status.rawValue)
                    writer.writeString(step.title)
                    writer.writeString(step.subtitle)
                    writer.writeString(step.previewPath)
                    writer.writeBool(step.isExpanded)
                    writer.writeString(step.inputLabel)
                    writer.writeString(step.inputText)
                    writer.writeString(step.outputLabel)
                    writer.writeString(step.outputText)
                    writer.writeString(step.emptyOutputLabel)
                }

            case .changedFilesCard(let title, let additions, let deletions, let viewDiffLabel, let footerToggleLabel, let files):
                writer.writeUInt8(5)
                writer.writeString(item.id)
                writer.writeString(item.turnID)
                writer.writeFloat(item.spacingTop)
                writer.writeString(title)
                writer.writeUInt32(additions)
                writer.writeUInt32(deletions)
                writer.writeString(viewDiffLabel)
                writer.writeString(footerToggleLabel)
                writer.writeUInt32(UInt32(files.count))
                for file in files {
                    writer.writeString(file.diffID)
                    writer.writeString(file.fileName)
                    writer.writeString(file.parentDir)
                    writer.writeString(file.fullPath)
                    writer.writeString(file.previewPath)
                    writer.writeString(file.extBadge)
                    writer.writeUInt32(file.badgeRGB)
                    writer.writeBool(file.isDeleted)
                    writer.writeString(file.deletedLabel)
                    writer.writeUInt32(file.additions)
                    writer.writeUInt32(file.deletions)
                }

            case .statusRow(let kind, let text):
                writer.writeUInt8(6)
                writer.writeString(item.id)
                writer.writeString(item.turnID)
                writer.writeFloat(item.spacingTop)
                writer.writeUInt8(kind)
                writer.writeString(text)

            case .subagentsCard(
                let title,
                let runningLabel,
                let filesSummary,
                let additions,
                let deletions,
                let hasDiffStats,
                let viewDiffLabel,
                let footerToggleLabel,
                let runs
            ):
                writer.writeUInt8(7)
                writer.writeString(item.id)
                writer.writeString(item.turnID)
                writer.writeFloat(item.spacingTop)
                writer.writeString(title)
                writer.writeString(runningLabel)
                writer.writeString(filesSummary)
                writer.writeUInt32(additions)
                writer.writeUInt32(deletions)
                writer.writeBool(hasDiffStats)
                writer.writeString(viewDiffLabel)
                writer.writeString(footerToggleLabel)
                writer.writeUInt32(UInt32(runs.count))
                for run in runs {
                    writer.writeString(run.subagentID)
                    writer.writeUInt8(run.status.rawValue)
                    writer.writeString(run.displayName)
                    writer.writeString(run.description)
                    writer.writeString(run.duration)
                    writer.writeUInt32(run.fileCount)
                    writer.writeString(run.filesLabel)
                    writer.writeUInt32(run.additions)
                    writer.writeUInt32(run.deletions)
                    writer.writeBool(run.canOpen)
                }

            case .checklistCard(
                let countLabel,
                let summary,
                let explanation,
                let progress,
                let tone,
                let isRunning,
                let isExpanded,
                let steps
            ):
                writer.writeUInt8(8)
                writer.writeString(item.id)
                writer.writeString(item.turnID)
                writer.writeFloat(item.spacingTop)
                writer.writeString(countLabel)
                writer.writeString(summary)
                writer.writeString(explanation)
                writer.writeFloat(progress)
                writer.writeUInt8(tone)
                writer.writeBool(isRunning)
                writer.writeBool(isExpanded)
                writer.writeUInt32(UInt32(steps.count))
                for step in steps {
                    writer.writeString(step.title)
                    writer.writeUInt8(step.status.rawValue)
                }
            }
        }
        return writer.data
    }
}

private struct BinaryWriter {
    var data: Data

    init(estimatedCapacity: Int) {
        self.data = Data()
        self.data.reserveCapacity(estimatedCapacity)
    }

    mutating func writeRawBytes(_ bytes: [UInt8]) {
        data.append(contentsOf: bytes)
    }

    mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    mutating func writeBool(_ value: Bool) {
        data.append(value ? 1 : 0)
    }

    mutating func writeUInt32(_ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    mutating func writeFloat(_ value: Float) {
        writeUInt32(value.bitPattern)
    }

    mutating func writeString(_ value: String) {
        let utf8 = value.utf8
        writeUInt32(UInt32(utf8.count))
        if !utf8.isEmpty {
            data.append(contentsOf: utf8)
        }
    }
}
