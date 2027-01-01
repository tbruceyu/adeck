import AppKit
import Foundation

/// Built-in QuickPalette commands. IDs are Adeck-owned (`qp:`) and never
/// collide with a third-party launcher namespace.
enum QPCommandID: String, CaseIterable, Sendable {
    case newAgentSession = "qp:new-agent-session"
    case clipboardHistory = "qp:clipboard-history"
    case screenshot = "qp:screenshot"
    case calculatorHistory = "qp:calculator-history"
    case searchFiles = "qp:search-files"
    case switchWindow = "qp:switch-window"
    case showNotes = "qp:show-notes"
    case createNote = "qp:create-note"
    case searchNotes = "qp:search-notes"
    case searchSnippets = "qp:search-snippets"
    case createSnippet = "qp:create-snippet"
    case searchQuicklinks = "qp:search-quicklinks"
    case createQuicklink = "qp:create-quicklink"
    case uninstallApp = "qp:uninstall-app"
    case fixGrammar = "qp:fix-grammar"
    case rewrite = "qp:rewrite"
    case translate = "qp:translate"
    case summarize = "qp:summarize"
    case exportSettings = "qp:export-settings"
    case importSettings = "qp:import-settings"
    case checkForUpdates = "qp:check-for-updates"
    case settings = "qp:settings"
    case about = "qp:about"
    case quitAdeck = "qp:quit-adeck"

    var title: String {
        switch self {
        case .newAgentSession: return String(localized: "New Agent Session")
        case .clipboardHistory: return String(localized: "Clipboard History")
        case .screenshot: return String(localized: "Screenshot & Screen Recording")
        case .calculatorHistory: return String(localized: "Calculator History")
        case .searchFiles: return String(localized: "Search Files")
        case .switchWindow: return String(localized: "Switch Window")
        case .showNotes: return String(localized: "Show Notes")
        case .createNote: return String(localized: "Create Note")
        case .searchNotes: return String(localized: "Search Notes")
        case .searchSnippets: return String(localized: "Search Snippets")
        case .createSnippet: return String(localized: "Create Snippet")
        case .searchQuicklinks: return String(localized: "Search Quicklinks")
        case .createQuicklink: return String(localized: "Create Quicklink")
        case .uninstallApp: return String(localized: "Uninstall App")
        case .fixGrammar: return String(localized: "Fix Grammar")
        case .rewrite: return String(localized: "Rewrite")
        case .translate: return String(localized: "Translate")
        case .summarize: return String(localized: "Summarize")
        case .exportSettings: return String(localized: "Export QuickPalette Settings")
        case .importSettings: return String(localized: "Import QuickPalette Settings")
        case .checkForUpdates: return String(localized: "Check for Updates")
        case .settings: return String(localized: "Open Settings")
        case .about: return String(localized: "About Adeck")
        case .quitAdeck: return String(localized: "Quit Adeck")
        }
    }

    var aliases: [String] {
        switch self {
        case .newAgentSession: return [
            "new agent", "agent session", "visual agent", "chat",
            "新建", "新建会话", "新建 agent", "可视化 agent",
        ]
        case .clipboardHistory: return ["clipboard", "剪贴板", "剪切板"]
        case .screenshot: return [
            "screenshot", "screen capture", "screen recording", "capture", "record screen",
            "截图", "截屏", "录屏", "屏幕录制",
        ]
        case .calculatorHistory: return ["calc", "calculator", "history", "计算器", "计算历史", "历史"]
        case .searchFiles: return ["files", "spotlight", "文件"]
        case .switchWindow: return ["switch window", "windows", "window switcher", "切换窗口", "窗口切换"]
        case .showNotes, .createNote, .searchNotes: return ["notes", "note", "笔记"]
        case .searchSnippets, .createSnippet: return ["snippet", "snippets", "片段"]
        case .searchQuicklinks, .createQuicklink: return ["quicklink", "link", "快捷链接"]
        case .uninstallApp: return ["uninstall", "remove app", "卸载"]
        case .fixGrammar: return ["grammar", "语法"]
        case .rewrite: return ["rewrite", "改写"]
        case .translate: return ["translate", "翻译"]
        case .summarize: return ["summarize", "总结"]
        case .exportSettings, .importSettings: return ["backup", "restore", "备份"]
        case .checkForUpdates: return ["update", "updates", "upgrade", "检查更新", "更新", "升级", "安装更新"]
        case .settings: return ["settings", "preferences", "设置"]
        case .about: return ["about", "关于"]
        case .quitAdeck: return ["quit", "exit", "退出"]
        }
    }

    var systemImage: String {
        switch self {
        case .newAgentSession: return "sparkles"
        case .clipboardHistory: return "doc.on.clipboard"
        case .screenshot: return "camera.viewfinder"
        case .calculatorHistory: return "plus.forwardslash.minus"
        case .searchFiles: return "doc.text.magnifyingglass"
        case .switchWindow: return "macwindow.on.rectangle"
        case .showNotes: return "text.page"
        case .createNote: return "note.text.badge.plus"
        case .searchNotes: return "text.magnifyingglass"
        case .searchSnippets: return "curlybraces"
        case .createSnippet: return "plus.rectangle.on.rectangle"
        case .searchQuicklinks: return "link"
        case .createQuicklink: return "link.badge.plus"
        case .uninstallApp: return "trash"
        case .fixGrammar: return "textformat.abc"
        case .rewrite: return "pencil.and.outline"
        case .translate: return "globe"
        case .summarize: return "text.redaction"
        case .exportSettings: return "square.and.arrow.up"
        case .importSettings: return "square.and.arrow.down"
        case .checkForUpdates: return "arrow.down.circle"
        case .settings: return "gearshape"
        case .about: return "info.circle"
        case .quitAdeck: return "power"
        }
    }

    var isEnabled: Bool {
        switch self {
        case .searchFiles: return QPKeys.fileSearchEnabled
        case .showNotes, .createNote, .searchNotes: return QPKeys.notesEnabled
        default: return true
        }
    }

    var showsOnEmptyQuery: Bool {
        switch self {
        // Clipboard History is already surfaced in the root Suggestions section,
        // and app settings/housekeeping entries stay search-only on the launch page.
        case .clipboardHistory, .exportSettings, .importSettings, .checkForUpdates, .settings, .about, .quitAdeck:
            return false
        default:
            return true
        }
    }

    /// Secondary category badge shown next to the title.
    var category: String? {
        switch self {
        case .calculatorHistory: return String(localized: "Calculator")
        default: return nil
        }
    }

    var accentColor: ALItem.SystemAccent {
        switch self {
        case .newAgentSession: return .purple
        case .calculatorHistory: return .red
        default: return .blue
        }
    }

    func makeItem(relevanceScore: Int? = nil) -> ALItem {
        ALItem(
            id: rawValue,
            kind: .catalog,
            title: title,
            subtitle: String(localized: "Command"),
            systemImage: systemImage,
            accentColor: accentColor,
            payload: rawValue,
            category: category,
            relevanceScore: relevanceScore
        )
    }
}

enum QPCatalog {
    /// Builds an emphasized dynamic update entry when an installable update is ready,
    /// replacing the idle `Check for Updates` item.
    static func dynamicUpdateItem(
        isInstallable: Bool,
        isReadyToInstall: Bool,
        statusText: String,
        badge: String?,
        iconName: String?,
        query: String
    ) -> (item: ALItem, score: Int)? {
        guard isInstallable else { return nil }
        let title = isReadyToInstall
            ? String(localized: "Install and Relaunch")
            : String(localized: "Open Update Window")
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let score: Int
        if trimmed.isEmpty {
            score = Int.max
        } else {
            let fields = [title, statusText, QPCommandID.checkForUpdates.title] + QPCommandID.checkForUpdates.aliases
            guard let best = fields.compactMap({ QPSearch.score(query: trimmed, candidate: $0) }).max() else {
                return nil
            }
            score = best
        }
        let item = ALItem(
            id: QPCommandID.checkForUpdates.rawValue,
            kind: .catalog,
            title: title,
            subtitle: statusText.isEmpty ? String(localized: "Command") : statusText,
            systemImage: iconName ?? "arrow.down.circle.fill",
            accentColor: .green,
            payload: QPCommandID.checkForUpdates.rawValue,
            category: badge,
            relevanceScore: trimmed.isEmpty ? nil : score
        )
        return (item, score)
    }

    @MainActor
    static func items(matching query: String) -> [ALItem] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let updateVM = (NSApp.delegate as? AppDelegate)?.updateController.viewModel
        let isInstallable = updateVM?.state.isInstallable == true
        let isReadyToInstall: Bool = if case .readyToInstall = updateVM?.state { true } else { false }
        let dynamicUpdate = dynamicUpdateItem(
            isInstallable: isInstallable,
            isReadyToInstall: isReadyToInstall,
            statusText: updateVM?.text ?? "",
            badge: updateVM?.badge,
            iconName: updateVM?.iconName,
            query: trimmed
        )

        if trimmed.isEmpty {
            var list: [ALItem] = []
            if let dynamicUpdate {
                list.append(dynamicUpdate.item)
            }
            list.append(contentsOf: QPCommandID.allCases.compactMap { id in
                guard id.isEnabled, id.showsOnEmptyQuery else { return nil }
                return id.makeItem()
            })
            return list
        }
        var scored: [(ALItem, Int)] = QPCommandID.allCases.compactMap { id -> (ALItem, Int)? in
            // Avoid duplicating the root Clipboard History suggestion entry, and replace
            // idle Check for Updates when an installable update is active.
            guard id.isEnabled, id != .clipboardHistory else { return nil }
            if id == .checkForUpdates, isInstallable { return nil }
            let fields = [id.title] + id.aliases
            guard let best = fields.compactMap({ QPSearch.score(query: trimmed, candidate: $0) }).max() else {
                return nil
            }
            return (id.makeItem(relevanceScore: best), best)
        }
        if let dynamicUpdate {
            scored.append((dynamicUpdate.item, dynamicUpdate.score))
        }
        return scored
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    static func command(forItemID id: String) -> QPCommandID? {
        QPCommandID(rawValue: id)
    }
}
