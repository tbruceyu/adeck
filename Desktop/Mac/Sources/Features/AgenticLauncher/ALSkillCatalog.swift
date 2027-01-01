import AppKit
import Foundation

/// A discovered agent skill (a `SKILL.md` file living in a `<name>/` directory).
struct ALSkill: Identifiable, Hashable, Sendable {
    let name: String
    let description: String
    let path: String
    let scope: String  // "workspace" | "global"

    var id: String { path }
}

/// Discovers `SKILL.md` skills the same way the browser agents page does: by
/// scanning well-known skill directories. Results are cached after the first
/// scan and only refreshed when explicitly asked (e.g. when the panel opens).
@MainActor
enum ALSkillCatalog {
    private static let maxCachedWorkspaces = 16
    private static let refreshTTL: TimeInterval = 60
    private static var cacheByWorkspace: [String: [ALSkill]] = [:]
    private static var lastRefreshedAt: [String: Date] = [:]
    private static var cacheOrder: [String] = []
    private static var refreshTasks: [String: Task<Void, Never>] = [:]

    /// Global (home-relative) skill directories, in priority order.
    private nonisolated static let globalSkillDirs = [
        ".agent-tty/skills",
        ".agents/skills",
        ".claude/skills",
        ".codex/skills",
        ".cursor/skills",
        ".cursor/skills-cursor",
        ".gemini/config/skills",
        ".config/opencode/skills",
    ]

    /// Re-scan disk for skills synchronously. Prefer `refreshAsync(workspace:)`
    /// on interactive paths to keep the main thread free of filesystem I/O.
    static func refresh(workspace: String? = nil) {
        store(scanDisk(workspace: workspace), for: workspace)
    }

    /// Re-scan disk off the main thread and update the bounded cache when done.
    /// Skips scanning when the workspace cache is still within `refreshTTL` unless
    /// `force` is true. `onComplete` receives `true` only when the discovered skill
    /// list actually changed.
    static func refreshAsync(
        workspace: String? = nil,
        force: Bool = false,
        onComplete: (@MainActor (Bool) -> Void)? = nil
    ) {
        let key = normalize(workspace)
        if !force,
           cacheByWorkspace[key] != nil,
           let lastRefresh = lastRefreshedAt[key],
           Date().timeIntervalSince(lastRefresh) < refreshTTL {
            return
        }
        guard refreshTasks[key] == nil || force else { return }
        refreshTasks[key]?.cancel()
        refreshTasks[key] = Task {
            let skills = await Task.detached(priority: .utility) {
                scanDisk(workspace: workspace)
            }.value
            guard !Task.isCancelled else { return }
            let changed = cacheByWorkspace[key] != skills
            store(skills, for: workspace)
            refreshTasks[key] = nil
            onComplete?(changed)
        }
    }

    /// Returns cached skills for `workspace` if already scanned, without hitting disk.
    static func cached(workspace: String? = nil) -> [ALSkill]? {
        cacheByWorkspace[normalize(workspace)]
    }

    /// Stores asynchronously discovered skills into the bounded main-actor cache.
    static func store(_ skills: [ALSkill], for workspace: String? = nil) {
        let key = normalize(workspace)
        cacheByWorkspace[key] = skills
        lastRefreshedAt[key] = Date()
        cacheOrder.removeAll(where: { $0 == key })
        cacheOrder.append(key)
        while cacheOrder.count > maxCachedWorkspaces {
            let evicted = cacheOrder.removeFirst()
            cacheByWorkspace.removeValue(forKey: evicted)
            lastRefreshedAt.removeValue(forKey: evicted)
        }
    }

    /// Performs the disk scan without requiring the main actor.
    nonisolated static func scanDisk(workspace: String? = nil) -> [ALSkill] {
        var results: [ALSkill] = []
        var seenNames = Set<String>()

        // Only inspect the focused terminal's current directory. We deliberately
        // do not walk parent directories, so unrelated project skills never leak
        // into the launcher.
        let normalizedWorkspace = normalize(workspace)
        if !normalizedWorkspace.isEmpty {
            for rel in globalSkillDirs {
                appendSkills(in: (normalizedWorkspace as NSString).appendingPathComponent(rel),
                             scope: "workspace", seenNames: &seenNames, into: &results)
            }
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for rel in globalSkillDirs {
            appendSkills(in: (home as NSString).appendingPathComponent(rel),
                         scope: "global", seenNames: &seenNames, into: &results)
        }

        return results
    }

    /// All discovered skills, cached independently for each terminal directory.
    static func all(workspace: String? = nil) -> [ALSkill] {
        let key = normalize(workspace)
        if let cached = cacheByWorkspace[key] { return cached }
        refresh(workspace: workspace)
        return cacheByWorkspace[key] ?? []
    }

    /// Skills whose name or description contains `query` (case-insensitive).
    static func search(_ query: String, workspace: String? = nil) -> [ALSkill] {
        let skills = all(workspace: workspace)
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return skills }
        return skills.filter {
            $0.name.lowercased().contains(q) || $0.description.lowercased().contains(q)
        }
    }

    private nonisolated static func appendSkills(
        in dir: String,
        scope: String,
        seenNames: inout Set<String>,
        into results: inout [ALSkill]
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return }
        for entry in entries.sorted() where !entry.hasPrefix(".") {
            let skillMd = (dir as NSString)
                .appendingPathComponent(entry)
                .appending("/SKILL.md")
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: skillMd, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  fm.isReadableFile(atPath: skillMd),
                  !seenNames.contains(entry)
            else { continue }
            seenNames.insert(entry)
            results.append(ALSkill(
                name: entry,
                description: firstDescriptionLine(ofFileAt: skillMd),
                path: skillMd,
                scope: scope
            ))
        }
    }

    /// Best-effort one-line description: a YAML frontmatter `description:` key
    /// (including folded/literal block scalars such as `>-` or `|`) if present,
    /// otherwise the first non-empty, non-heading line.
    nonisolated static func firstDescriptionLine(ofFileAt path: String) -> String {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            return String(localized: "Skill")
        }
        return firstDescriptionLine(fromContent: content)
    }

    nonisolated static func firstDescriptionLine(fromContent content: String) -> String {
        let lines = content.components(separatedBy: .newlines)

        if lines.first?.trimmingCharacters(in: .whitespaces) == "---" {
            let frontmatter = Array(lines.dropFirst())
            var idx = 0
            while idx < frontmatter.count {
                let raw = frontmatter[idx]
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed == "---" { break }
                if trimmed.lowercased().hasPrefix("description:") {
                    let rawValue = trimmed
                        .dropFirst("description:".count)
                        .trimmingCharacters(in: .whitespaces)
                    if isYAMLBlockScalarIndicator(rawValue) {
                        var blockLines: [String] = []
                        var nextIdx = idx + 1
                        while nextIdx < frontmatter.count {
                            let candidate = frontmatter[nextIdx]
                            let candTrimmed = candidate.trimmingCharacters(in: .whitespaces)
                            if candTrimmed == "---" { break }
                            if candTrimmed.isEmpty {
                                if !blockLines.isEmpty { break }
                                nextIdx += 1
                                continue
                            }
                            if candidate.first == " " || candidate.first == "\t" {
                                blockLines.append(candTrimmed)
                                nextIdx += 1
                            } else {
                                break
                            }
                        }
                        let joined = blockLines.joined(separator: " ")
                        if !joined.isEmpty { return String(joined.prefix(140)) }
                    } else {
                        let cleaned = stripOuterYAMLQuotes(rawValue)
                        if !cleaned.isEmpty { return String(cleaned.prefix(140)) }
                    }
                }
                idx += 1
            }
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed == "---" { continue }
            return String(trimmed.prefix(140))
        }
        return String(localized: "Skill")
    }

    private nonisolated static func isYAMLBlockScalarIndicator(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty
            || trimmed == ">"
            || trimmed == ">-"
            || trimmed == ">+"
            || trimmed == "|"
            || trimmed == "|-"
            || trimmed == "|+"
    }

    private nonisolated static func stripOuterYAMLQuotes(_ value: String) -> String {
        guard value.count >= 2 else { return value }
        if (value.hasPrefix("\"") && value.hasSuffix("\""))
            || (value.hasPrefix("'") && value.hasSuffix("'")) {
            return String(value.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespaces)
        }
        return value
    }

    private nonisolated static func normalize(_ workspace: String?) -> String {
        guard let workspace, !workspace.isEmpty else { return "" }
        return URL(fileURLWithPath: workspace)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }
}

/// Resolves the workspace directory the launcher should scan for workspace-scoped
/// skills: the focused terminal's working directory, when available.
@MainActor
enum ALWorkspace {
    static func current() -> String? {
        let focusedSurface = NSApp.keyWindow?.firstResponder as? Ghostty.SurfaceView
            ?? TerminalController.preferredParent?.focusedSurface
        guard let pwd = focusedSurface?.effectivePwd,
              !pwd.isEmpty else { return nil }
        return pwd
    }
}
