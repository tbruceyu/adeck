import Combine
import Foundation

/// Bidirectional Quick Command shared between macOS Adeck and paired iOS devices.
struct RemoteQuickCommand: Codable, Identifiable, Equatable, Hashable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case terminal
        case prompt
    }

    let id: String
    var title: String
    var body: String
    var kind: Kind
    var autoEnter: Bool
    var scope: String
    var workspace: String?

    static let maxItems = 100
    static let maxTitleLength = 128
    static let maxBodyLength = 4_096

    init(
        id: String = UUID().uuidString.lowercased(),
        title: String,
        body: String,
        kind: Kind = .terminal,
        autoEnter: Bool = true,
        scope: String = "global",
        workspace: String? = nil
    ) {
        self.id = id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? UUID().uuidString.lowercased()
            : id.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxTitleLength))
        self.body = String(body.prefix(Self.maxBodyLength))
        self.kind = kind
        self.autoEnter = autoEnter
        let normalizedScope = scope == "workspace" && workspace?.hasPrefix("/") == true
            ? "workspace"
            : "global"
        self.scope = normalizedScope
        self.workspace = normalizedScope == "workspace" ? workspace : nil
    }

    var dictionary: [String: Any] {
        var result: [String: Any] = [
            "id": id,
            "title": title,
            "body": body,
            "kind": kind.rawValue,
            "auto_enter": autoEnter,
            "scope": scope,
        ]
        if let workspace {
            result["workspace"] = workspace
        }
        return result
    }

    static func fromDictionary(_ dict: [String: Any]) -> RemoteQuickCommand? {
        guard let id = dict["id"] as? String,
              let title = dict["title"] as? String,
              let body = dict["body"] as? String,
              let rawKind = dict["kind"] as? String,
              let kind = Kind(rawValue: rawKind) else {
            return nil
        }
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, trimmedID.count <= 64,
              !trimmedTitle.isEmpty, trimmedTitle.count <= maxTitleLength,
              body.count <= maxBodyLength else {
            return nil
        }
        let autoEnter = dict["auto_enter"] as? Bool ?? true
        let scope = (dict["scope"] as? String) ?? "global"
        let workspace = dict["workspace"] as? String
        if scope == "workspace" {
            guard let workspace,
                  workspace.hasPrefix("/"),
                  !workspace.contains("\0"),
                  workspace.count <= 4_096 else {
                return nil
            }
        }
        return RemoteQuickCommand(
            id: trimmedID,
            title: trimmedTitle,
            body: body,
            kind: kind,
            autoEnter: autoEnter,
            scope: scope,
            workspace: workspace
        )
    }
}

/// Persistent desktop source of truth for Quick Commands synced to paired phones.
@MainActor
final class QuickCommandsStore: ObservableObject {
    static let shared = QuickCommandsStore()

    private static let defaultsKey = "remote.quickCommands.v1"
    private static let seededKey = "remote.quickCommands.seeded.v1"

    @Published private(set) var commands: [RemoteQuickCommand] = []
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .ghostty) {
        self.defaults = defaults
        load()
    }

    @discardableResult
    func upsert(_ command: RemoteQuickCommand) -> Bool {
        guard !command.title.isEmpty else { return false }
        if let index = commands.firstIndex(where: { $0.id == command.id }) {
            commands[index] = command
        } else {
            guard commands.count < RemoteQuickCommand.maxItems else { return false }
            commands.append(command)
        }
        persist()
        return true
    }

    @discardableResult
    func delete(id: String) -> Bool {
        let before = commands.count
        commands.removeAll { $0.id == id }
        guard commands.count != before else { return false }
        persist()
        return true
    }

    private func load() {
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([RemoteQuickCommand].self, from: data) {
            commands = decoded
            return
        }
        if !defaults.bool(forKey: Self.seededKey) {
            commands = Self.defaultCommands
            defaults.set(true, forKey: Self.seededKey)
            persist()
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(commands) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    static let defaultCommands: [RemoteQuickCommand] = [
        RemoteQuickCommand(
            id: "builtin-git-status",
            title: "Git Status",
            body: "git status --short",
            kind: .terminal,
            autoEnter: true
        ),
        RemoteQuickCommand(
            id: "builtin-git-diff-stat",
            title: "Git Diff Stat",
            body: "git diff --stat",
            kind: .terminal,
            autoEnter: true
        ),
        RemoteQuickCommand(
            id: "builtin-review-changes",
            title: "Review Uncommitted Changes",
            body: "Review my current uncommitted git diff for bugs, edge cases, and missing tests.",
            kind: .prompt,
            autoEnter: true
        ),
        RemoteQuickCommand(
            id: "builtin-summarize-progress",
            title: "Summarize Progress",
            body: "Summarize what has been completed so far, what remains, and any blockers.",
            kind: .prompt,
            autoEnter: true
        ),
    ]
}
