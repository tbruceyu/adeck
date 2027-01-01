import AppKit
import AdeckCore
import AdeckHUD
import Combine

/// Remembers the title a terminal was showing while an agent session ran, keyed
/// by that session's id.
///
/// Claude and Codex record a summary of their own that history rows can read
/// back off disk, but Cursor and Gemini record nothing — the only
/// place their summary ever appears is the pty title, which is gone the moment
/// the tab closes. Capturing it here is what lets a closed session still show
/// the same text the terminal did instead of falling back to the first prompt.
@MainActor
final class AgentSessionTitleStore {
    static let shared = AgentSessionTitleStore()

    static let defaultsKey = "agentSessionTerminalTitles"
    private static let maxEntries = 400

    private let indexDatabase: AdeckIndexDatabase
    /// Latest usable title per surface, including surfaces AdeckHUD has not
    /// bound to a session yet — an agent typically sets its title before its
    /// first hook event arrives.
    private var titlesBySurface: [String: String] = [:]
    private var titlesBySession: [String: String] = [:]
    /// Session ids in insertion order, oldest first, so trimming drops the
    /// least recently seen session rather than an arbitrary one.
    private var order: [String] = []
    private var dirtySessionIDs: Set<String> = []
    private var persistScheduled = false

    init(
        indexDatabase: AdeckIndexDatabase = .shared,
        legacyDefaults: UserDefaults? = .standard
    ) {
        self.indexDatabase = indexDatabase
        if let legacyDefaults {
            indexDatabase.importLegacyTerminalTitlesIfNeeded(
                from: legacyDefaults,
                defaultsKey: Self.defaultsKey,
                maxEntries: Self.maxEntries
            )
        }
        for entry in indexDatabase.loadTerminalTitles(limit: Self.maxEntries) {
            guard let usable = Self.usableTitle(entry.title) else { continue }
            if titlesBySession.updateValue(usable, forKey: entry.sessionID) == nil {
                order.append(entry.sessionID)
            }
        }
    }

    /// Record a surface's new pty title. Titles that are really just the shell
    /// reporting where it is are dropped, so a plain prompt never masquerades as
    /// an agent summary.
    func noteSurfaceTitle(surfaceID: UUID, title: String) {
        guard let usable = Self.usableTitle(title) else { return }
        let key = surfaceID.uuidString
        guard titlesBySurface[key] != usable else { return }
        titlesBySurface[key] = usable
        bind(surfaceID: key, title: usable)
    }

    /// Re-resolve every surface we hold a title for. Hooks routinely arrive
    /// after the agent set its title, so binding only when the title changes
    /// would lose the session's whole first turn.
    func refreshBindings() {
        for (surfaceID, title) in titlesBySurface {
            bind(surfaceID: surfaceID, title: title)
        }
    }

    func title(forSessionID sessionID: String) -> String? {
        guard let raw = titlesBySession[sessionID] else { return nil }
        return Self.usableTitle(raw)
    }

    /// Bind one last time before dropping the surface, so a session whose
    /// terminal closes right after its final title change is still recorded.
    func forgetSurface(_ surfaceID: String) {
        guard let title = titlesBySurface.removeValue(forKey: surfaceID) else { return }
        bind(surfaceID: surfaceID, title: title)
    }

    private func bind(surfaceID: String, title: String) {
        guard let match = AdeckHUDManager.shared.session(forSurfaceId: surfaceID) else { return }
        guard titlesBySession[match.sessionId] != title else { return }
        if titlesBySession.updateValue(title, forKey: match.sessionId) == nil {
            order.append(match.sessionId)
            trim()
        }
        dirtySessionIDs.insert(match.sessionId)
        schedulePersist()
    }

    private func trim() {
        while order.count > Self.maxEntries {
            let evicted = order.removeFirst()
            titlesBySession.removeValue(forKey: evicted)
            dirtySessionIDs.remove(evicted)
        }
    }

    /// Coalesce the writes: an agent that repaints its title on every tool call
    /// would otherwise write to SQLite dozens of times a turn.
    private func schedulePersist() {
        guard !persistScheduled else { return }
        persistScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.persistScheduled = false
            self.persist()
        }
    }

    private func persist() {
        guard !dirtySessionIDs.isEmpty else { return }
        let pending = dirtySessionIDs
        dirtySessionIDs.removeAll(keepingCapacity: true)
        let batch: [(sessionID: String, title: String)] = order.compactMap { sessionID in
            guard pending.contains(sessionID), let title = titlesBySession[sessionID] else { return nil }
            return (sessionID: sessionID, title: title)
        }
        indexDatabase.upsertTerminalTitles(batch, maxEntries: Self.maxEntries)
    }

    /// Strips the decoration a shell adds and rejects titles that only restate
    /// the working directory or a raw Agent CLI / shell launch command line
    /// (such as `agy --dangerously-skip-permissions` or `claude --resume ...`).
    /// `user@host:~/path` collapses to the path it is, which then fails the
    /// path check like any other bare directory would.
    static func usableTitle(_ raw: String) -> String? {
        var text = raw.strippingBellPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if let colon = text.firstIndex(of: ":"), text[text.startIndex..<colon].contains("@") {
            text = String(text[text.index(after: colon)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty, text != "Terminal" else { return nil }
        guard !text.hasPrefix("/"),
              !text.hasPrefix("~"),
              !text.hasPrefix("…/"),
              !text.hasPrefix(".../") else { return nil }
        guard !isRawLaunchCommandTitle(text) else { return nil }
        return text
    }

    private static let rawLaunchExecutables: Set<String> = [
        "agy", "antigravity", "antigravity-cli",
        "claude", "codex", "cursor", "cursor-agent",
        "gemini", "opencode", "trae", "traecli", "traex",
        "qoder", "qodercli", "copilot", "droid", "kimi", "qwen",
        "zsh", "bash", "fish", "sh", "tcsh", "ksh",
    ]

    private static let genericAgentNames: Set<String> = [
        "claude code", "google antigravity", "cursor cli", "gemini cli",
    ]

    /// Returns `true` when `text` is just a shell/Agent CLI executable name,
    /// directory-change preamble (`cd -- /path`), or compound launch invocation
    /// (e.g. `cd -- /path && agy --dangerously-skip-permissions`,
    /// `claude --resume abc`, `codex resume 123`) rather than a session summary.
    private static func isRawLaunchCommandTitle(_ text: String) -> Bool {
        let lower = text.lowercased()
        if rawLaunchExecutables.contains(lower) || genericAgentNames.contains(lower) {
            return true
        }
        let segments = splitShellCommandSegments(lower)
        guard !segments.isEmpty else { return false }
        if segments.count == 1 {
            return isRawShellOrAgentSegment(segments[0])
        }
        return segments.allSatisfy { isRawShellOrAgentSegment($0) }
    }

    private static func splitShellCommandSegments(_ text: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var index = text.startIndex

        while index < text.endIndex {
            let ch = text[index]
            if ch == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
                current.append(ch)
                index = text.index(after: index)
                continue
            }
            if ch == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
                current.append(ch)
                index = text.index(after: index)
                continue
            }
            if !inSingleQuote && !inDoubleQuote {
                let nextIndex = text.index(after: index)
                if ch == ";" {
                    let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { segments.append(trimmed) }
                    current.removeAll(keepingCapacity: true)
                    index = nextIndex
                    continue
                }
                if (ch == "&" || ch == "|"),
                   nextIndex < text.endIndex,
                   text[nextIndex] == ch {
                    let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { segments.append(trimmed) }
                    current.removeAll(keepingCapacity: true)
                    index = text.index(after: nextIndex)
                    continue
                }
            }
            current.append(ch)
            index = text.index(after: index)
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            segments.append(tail)
        }
        return segments
    }

    private static func isRawShellOrAgentSegment(_ segment: String) -> Bool {
        var tokens = tokenizeShellSegment(segment)
        guard !tokens.isEmpty else { return false }

        // Strip leading shell wrappers (`env`, `exec`, `command`, `nohup`, `VAR=val`).
        while !tokens.isEmpty {
            let head = tokens[0]
            let headName = (head as NSString).lastPathComponent
            if headName == "exec" || headName == "env" || headName == "command" || headName == "nohup" {
                tokens.removeFirst()
                continue
            }
            if isShellEnvAssignment(head) {
                tokens.removeFirst()
                continue
            }
            break
        }
        guard !tokens.isEmpty else { return true }

        let first = tokens[0]
        let firstExecutable = (first as NSString).lastPathComponent

        // Shell directory-change or environment preambles (e.g. `cd -- /path`, `cd ~/proj`).
        if firstExecutable == "cd" || firstExecutable == "pushd" {
            if tokens.count == 1 { return true }
            let second = tokens[1]
            if second == "--" || second == "-" || second.hasPrefix("/") || second.hasPrefix("~")
                || second.hasPrefix(".") || second.hasPrefix("$") || second.contains("/") {
                return true
            }
            return false
        }
        if firstExecutable == "export" || firstExecutable == "unset" {
            return tokens.count >= 2 && (isShellEnvAssignment(tokens[1]) || tokens[1].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" })
        }

        if rawLaunchExecutables.contains(firstExecutable) {
            if tokens.count == 1 { return true }
            let second = tokens[1]
            if second.hasPrefix("-") {
                return true
            }
            // Also reject subcommand invocations like `codex resume <id>` or `agy chat`.
            let launchSubcommands: Set<String> = [
                "resume", "continue", "chat", "run", "exec", "serve", "login", "auth",
            ]
            return launchSubcommands.contains(second)
        }
        return false
    }

    /// Splits a single shell command segment into unquoted tokens while respecting
    /// single/double quotes and backslash escapes so paths with spaces stay intact.
    private static func tokenizeShellSegment(_ segment: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false

        for ch in segment {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && !inSingleQuote {
                escaped = true
                continue
            }
            if ch == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
                continue
            }
            if ch == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
                continue
            }
            if ch.isWhitespace && !inSingleQuote && !inDoubleQuote {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func isShellEnvAssignment(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "="), eq > token.startIndex else { return false }
        let name = token[..<eq]
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}

/// Persists user-assigned display names for agent history sessions locally in
/// Adeck without modifying any third-party CLI transcripts or databases.
///
/// Unlike `AgentSessionTitleStore` (which caches ephemeral terminal pty titles
/// with a bounded LRU and yields to agent summaries), explicit custom titles
/// take precedence over derived prompts and agent-generated summaries until
/// cleared by the user.
@MainActor
final class AgentSessionCustomTitleStore: ObservableObject {
    static let shared = AgentSessionCustomTitleStore()

    static let defaultsKey = "agentSessionCustomTitles"
    static let didChangeNotification = Notification.Name("dev.adeck.mac.agentSessionCustomTitlesDidChange")
    static let changedKeyUserInfoKey = "key"

    @Published private(set) var titles: [String: String]

    private let stateDatabase: AdeckStateDatabase?
    private let fallbackDefaults: UserDefaults?

    init(
        database: AdeckStateDatabase = .shared,
        legacyDefaults: UserDefaults? = .standard
    ) {
        self.stateDatabase = database
        self.fallbackDefaults = nil
        if let legacyDefaults {
            database.importLegacySessionCustomTitlesIfNeeded(
                from: legacyDefaults,
                defaultsKey: Self.defaultsKey
            )
        }
        self.titles = database.loadAllSessionCustomTitles()
    }

    /// Legacy UserDefaults-backed initializer kept for isolated tests.
    init(defaults: UserDefaults) {
        self.stateDatabase = nil
        self.fallbackDefaults = defaults
        self.titles = Self.decode(defaults.data(forKey: Self.defaultsKey))
    }

    static func key(
        sourceID: String,
        sessionID: String,
        remoteHostKey: String? = nil
    ) -> String {
        let normalizedSource = sourceID
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedSession = sessionID
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let host = remoteHostKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty {
            return "remote:\(host):\(normalizedSource):\(normalizedSession)"
        }
        return "\(normalizedSource):\(normalizedSession)"
    }

    static func key(for record: AgentSessionRecord) -> String {
        let remoteHostKey: String? = if record.isRemote {
            record.remoteEndpoint?.hostKey ?? record.remoteEndpoint?.displayHost ?? "remote"
        } else {
            nil
        }
        return key(
            sourceID: record.source.id,
            sessionID: record.id,
            remoteHostKey: remoteHostKey
        )
    }

    static func normalizeTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return singleLine.isEmpty ? nil : singleLine
    }

    func title(forKey key: String) -> String? {
        guard let value = titles[key], !value.isEmpty else { return nil }
        return value
    }

    func title(for record: AgentSessionRecord) -> String? {
        title(forKey: Self.key(for: record))
    }

    /// Sets a custom title for the session key. Blank input clears the override
    /// so the session returns to its default title.
    func setTitle(_ rawTitle: String?, forKey key: String) {
        guard !key.isEmpty else { return }
        let normalized = Self.normalizeTitle(rawTitle)
        if let normalized {
            guard titles[key] != normalized else { return }
            titles[key] = normalized
        } else {
            guard titles.removeValue(forKey: key) != nil else { return }
        }
        if let stateDatabase {
            stateDatabase.setSessionCustomTitle(normalized, forKey: key)
        } else {
            persistToFallbackDefaults()
        }
        NotificationCenter.default.post(
            name: Self.didChangeNotification,
            object: self,
            userInfo: [Self.changedKeyUserInfoKey: key]
        )
    }

    func setTitle(_ rawTitle: String?, for record: AgentSessionRecord) {
        setTitle(rawTitle, forKey: Self.key(for: record))
    }

    func removeTitle(for record: AgentSessionRecord) {
        setTitle(nil, forKey: Self.key(for: record))
    }

    /// Projects `record` with any active local custom title, preserving its
    /// original title metadata so clearing the override restores it cleanly.
    func applyingCustomTitle(to record: AgentSessionRecord) -> AgentSessionRecord {
        if let custom = title(for: record) {
            return AgentSessionRecord(
                id: record.id,
                source: record.source,
                title: custom,
                transcriptPath: record.transcriptPath,
                lastModified: record.lastModified,
                isRunning: record.isRunning,
                titleIsSummary: true,
                isRemote: record.isRemote,
                remoteEndpoint: record.remoteEndpoint,
                defaultTitle: record.defaultTitle ?? record.title,
                defaultTitleIsSummary: record.defaultTitleIsSummary ?? record.titleIsSummary,
                liveSurfaceID: record.liveSurfaceID
            )
        }
        if let defaultTitle = record.defaultTitle {
            return AgentSessionRecord(
                id: record.id,
                source: record.source,
                title: defaultTitle,
                transcriptPath: record.transcriptPath,
                lastModified: record.lastModified,
                isRunning: record.isRunning,
                titleIsSummary: record.defaultTitleIsSummary ?? record.titleIsSummary,
                isRemote: record.isRemote,
                remoteEndpoint: record.remoteEndpoint,
                defaultTitle: nil,
                defaultTitleIsSummary: nil,
                liveSurfaceID: record.liveSurfaceID
            )
        }
        return record
    }

    private func persistToFallbackDefaults() {
        guard let fallbackDefaults,
              let data = try? JSONEncoder().encode(titles) else { return }
        fallbackDefaults.set(data, forKey: Self.defaultsKey)
    }

    private static func decode(_ data: Data?) -> [String: String] {
        guard let data,
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return decoded
    }
}

/// Prompts for a local display-name override on an agent history session.
/// Blank input clears the override and restores the default session title.
@MainActor
enum AgentSessionRenameAlert {
    static func prompt(
        for record: AgentSessionRecord,
        anchorWindow: NSWindow? = nil,
        store: AgentSessionCustomTitleStore = .shared
    ) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Rename Session")
        alert.informativeText = String(localized: "Leave blank to restore the default session title.")
        alert.alertStyle = .informational

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = String(localized: "Session Name")
        field.stringValue = store.title(for: record) ?? record.title
        alert.accessoryView = field

        alert.addButton(withTitle: String(localized: "Rename"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field

        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            store.setTitle(field.stringValue, for: record)
        }

        let hostWindow = anchorWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        if let hostWindow, hostWindow.isVisible {
            alert.beginSheetModal(for: hostWindow, completionHandler: completion)
            DispatchQueue.main.async {
                alert.window.makeFirstResponder(field)
                field.selectText(nil)
            }
        } else {
            completion(alert.runModal())
        }
    }
}

/// Persistent in-memory + SQLite store tracking each Agent session's observed
/// permission mode, validated CLI launch arguments (e.g. `--model`, bypass/sandbox
/// flags), and wrapper executable override so historical resumes, forks, and
/// copied resume commands preserve the original terminal's permissions.
@MainActor
final class AgentSessionLaunchProfileStore: ObservableObject {
    static let shared = AgentSessionLaunchProfileStore()

    @Published private(set) var profiles: [String: AgentSessionLaunchProfile]

    private let stateDatabase: AdeckStateDatabase?

    init(database: AdeckStateDatabase? = .shared) {
        self.stateDatabase = database
        self.profiles = database?.loadAllSessionLaunchProfiles() ?? [:]
    }

    static func key(
        sourceID: String,
        sessionID: String,
        remoteHostKey: String? = nil
    ) -> String {
        let canonicalSource = AgentResumeCommand.canonicalAgentID(sourceID)
        return AgentSessionCustomTitleStore.key(
            sourceID: canonicalSource,
            sessionID: sessionID,
            remoteHostKey: remoteHostKey
        )
    }

    static func key(for record: AgentSessionRecord) -> String {
        let remoteHostKey: String? = if record.isRemote {
            record.remoteEndpoint?.hostKey ?? record.remoteEndpoint?.displayHost ?? "remote"
        } else {
            nil
        }
        return key(
            sourceID: record.source.id,
            sessionID: record.id,
            remoteHostKey: remoteHostKey
        )
    }

    func profile(
        agentID: String,
        sessionID: String,
        remoteHostKey: String? = nil
    ) -> AgentSessionLaunchProfile? {
        guard !sessionID.isEmpty else { return nil }
        let k = Self.key(sourceID: agentID, sessionID: sessionID, remoteHostKey: remoteHostKey)
        return profiles[k]
    }

    func profile(for record: AgentSessionRecord) -> AgentSessionLaunchProfile? {
        guard !record.isSyntheticSessionID else { return nil }
        return profiles[Self.key(for: record)]
    }

    /// Saves or merges observed launch metadata for a real (non-synthetic) session.
    /// Does not perform synchronous IPC; callers that need permission-flag merging
    /// via AdeckDaemon should compute `launchArguments` off the main thread or rely
    /// on `AgentResumeCommand.buildCommand(..., profile:)` at execution time.
    func save(
        agentID: String,
        sessionID: String,
        permissionMode: String?,
        launchArguments: [String] = [],
        executableOverride: String? = nil,
        remoteHostKey: String? = nil,
        mergeWithExisting: Bool = true
    ) {
        let trimmedSession = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !SessionSnapshot.isSyntheticSessionId(trimmedSession) else {
            return
        }

        let k = Self.key(
            sourceID: agentID,
            sessionID: trimmedSession,
            remoteHostKey: remoteHostKey
        )
        let incoming = AgentSessionLaunchProfile(
            permissionMode: permissionMode,
            launchArguments: launchArguments,
            executableOverride: executableOverride
        )

        let resolved: AgentSessionLaunchProfile
        if mergeWithExisting, let existing = profiles[k] {
            let mergedPermission = incoming.permissionMode ?? existing.permissionMode
            let mergedExecutable = incoming.executableOverride ?? existing.executableOverride
            let mergedArgs: [String]
            if !incoming.launchArguments.isEmpty {
                mergedArgs = incoming.launchArguments
            } else {
                mergedArgs = existing.launchArguments
            }
            resolved = AgentSessionLaunchProfile(
                permissionMode: mergedPermission,
                launchArguments: mergedArgs,
                executableOverride: mergedExecutable
            )
        } else {
            resolved = incoming
        }

        guard !resolved.isEmpty else { return }
        guard profiles[k] != resolved else { return }
        profiles[k] = resolved
        stateDatabase?.setSessionLaunchProfile(resolved, forKey: k)
    }

    /// Updates only the session's live `permissionMode` (e.g. after a mid-session
    /// mode toggle in the composer or a hook update) while preserving any stored
    /// non-permission launch arguments (`--model`, executable override).
    func updatePermissionMode(
        _ permissionMode: String?,
        agentID: String,
        sessionID: String,
        remoteHostKey: String? = nil
    ) {
        let trimmedSession = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !SessionSnapshot.isSyntheticSessionId(trimmedSession),
              let trimmedMode = permissionMode?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmedMode.isEmpty else {
            return
        }
        let canonical = AgentResumeCommand.canonicalAgentID(agentID)
        let existing = profile(agentID: canonical, sessionID: trimmedSession, remoteHostKey: remoteHostKey)
        let baseArgs = existing?.launchArguments ?? []
        let executable = existing?.executableOverride

        // Persist the mode immediately so zero-I/O reads reflect it right away, then
        // normalize merged CLI flags asynchronously via AdeckDaemon off the main thread.
        save(
            agentID: canonical,
            sessionID: trimmedSession,
            permissionMode: trimmedMode,
            launchArguments: baseArgs,
            executableOverride: executable,
            remoteHostKey: remoteHostKey,
            mergeWithExisting: true
        )

        Task.detached(priority: .utility) { [weak self] in
            let mergedArgs = AgentLaunchFlagsExtractor.mergingPermissionMode(
                trimmedMode,
                forAgentID: canonical,
                into: baseArgs,
                overrideExisting: true
            )
            await MainActor.run {
                self?.save(
                    agentID: canonical,
                    sessionID: trimmedSession,
                    permissionMode: trimmedMode,
                    launchArguments: mergedArgs,
                    executableOverride: executable,
                    remoteHostKey: remoteHostKey,
                    mergeWithExisting: false
                )
            }
        }
    }

    func removeProfile(for record: AgentSessionRecord) {
        guard !record.isSyntheticSessionID else { return }
        let k = Self.key(for: record)
        guard profiles.removeValue(forKey: k) != nil else { return }
        stateDatabase?.setSessionLaunchProfile(nil, forKey: k)
    }

    /// Resolves the freshest launch profile for a session off the main thread:
    /// 1. Live foreground process + hook state if the session is currently active.
    /// 2. Persisted `session_meta` profile in SQLite.
    /// 3. Fallback transcript tail parsing (Claude / Codex / TraeCli) for older
    ///    sessions recorded before persistence was added (cached once discovered).
    func resolveProfile(
        agentID: String,
        sessionID: String,
        transcriptPath: String? = nil,
        isRemote: Bool = false,
        remoteHostKey: String? = nil,
        liveSurface: Ghostty.SurfaceView? = nil
    ) async -> AgentSessionLaunchProfile? {
        let canonical = AgentResumeCommand.canonicalAgentID(agentID)
        let stored = profile(agentID: canonical, sessionID: sessionID, remoteHostKey: remoteHostKey)

        // 1. Live session inspection when a live surface is attached or active.
        let activeMatch: (surface: Ghostty.SurfaceView, snapshot: SessionSnapshot)? = {
            if let liveSurface {
                let surfaceID = liveSurface.id.uuidString
                if let match = AdeckHUDManager.shared.session(forSurfaceId: surfaceID),
                   AgentSessionActions.isLiveForegroundSession(surface: liveSurface, session: match.session) {
                    return (liveSurface, match.session)
                }
                return AgentSessionActions.liveSessionMatch(
                    agentID: canonical,
                    sessionID: sessionID,
                    liveSurfaceID: surfaceID
                )
            }
            return AgentSessionActions.liveSessionMatch(agentID: canonical, sessionID: sessionID)
        }()

        if let activeMatch {
            let fgPID = activeMatch.surface.surfaceModel?.foregroundPID ?? 0
            let hookCliPID = activeMatch.snapshot.cliPid
            let hookPerm = activeMatch.snapshot.permissionMode
            let hookYolo = activeMatch.snapshot.isYoloMode
            let liveViewport = activeMatch.surface.visibleContentsSnapshot()
            let restored = activeMatch.surface.restoredAgentSession

            let liveProfile = await Task.detached(priority: .userInitiated) { () -> AgentSessionLaunchProfile? in
                var foregroundProcesses: [Ghostty.Surface.ProcessIdentity] = []
                if !isRemote, fgPID > 0 {
                    foregroundProcesses = Ghostty.Surface.processIdentitiesByGroup([fgPID])[fgPID] ?? []
                }
                var extracted = AgentLaunchFlagsExtractor.extract(from: foregroundProcesses)
                if extracted == nil, !isRemote, let cliPid = hookCliPID, cliPid > 0,
                   let proc = Ghostty.Surface.processIdentity(forPID: Int(cliPid)) {
                    extracted = AgentLaunchFlagsExtractor.extract(from: [proc])
                }
                let resolvedPerm = AgentLaunchFlagsExtractor.resolveLivePermissionMode(
                    hookPermissionMode: hookPerm,
                    hookIsYoloMode: hookYolo,
                    liveViewport: liveViewport,
                    argvPermissionMode: extracted?.permissionMode ?? restored?.permissionMode ?? stored?.permissionMode
                )
                let baseArgs = extracted?.safeArguments ?? restored?.launchArguments ?? stored?.launchArguments ?? []
                let mergedArgs = AgentLaunchFlagsExtractor.mergingPermissionMode(
                    resolvedPerm.permissionMode,
                    forAgentID: canonical,
                    into: baseArgs,
                    overrideExisting: resolvedPerm.isLiveOverride
                )
                let effectivePerm: String? = {
                    if canonical == "agy",
                       mergedArgs.contains("--dangerously-skip-permissions"),
                       resolvedPerm.permissionMode == AgentLivePermissionMode.defaultMode.rawValue {
                        return AgentLivePermissionMode.fullAccess.rawValue
                    }
                    return resolvedPerm.permissionMode
                }()
                let executable = extracted?.executableOverride
                    ?? restored?.executableOverride
                    ?? stored?.executableOverride
                let candidate = AgentSessionLaunchProfile(
                    permissionMode: effectivePerm,
                    launchArguments: mergedArgs,
                    executableOverride: executable
                )
                return candidate.isEmpty ? nil : candidate
            }.value

            if let liveProfile {
                save(
                    agentID: canonical,
                    sessionID: sessionID,
                    permissionMode: liveProfile.permissionMode,
                    launchArguments: liveProfile.launchArguments,
                    executableOverride: liveProfile.executableOverride,
                    remoteHostKey: remoteHostKey,
                    mergeWithExisting: false
                )
                return liveProfile
            }
        }

        // 2. Stored profile in SQLite.
        if let stored, !stored.isEmpty {
            return stored
        }

        // 3. Fallback: inspect local transcript tail for older sessions without stored metadata.
        guard !isRemote else { return nil }
        let resolvedTranscriptPath: String? = {
            if let transcriptPath, !transcriptPath.isEmpty { return transcriptPath }
            let source = AgentSessionRecord.source(forSessionSource: canonical)
            return AgentSessionScanner.cachedSession(source: source, sessionID: sessionID)?.transcriptPath
        }()
        guard let resolvedTranscriptPath, !resolvedTranscriptPath.isEmpty else { return nil }

        let fallbackProfile = await Task.detached(priority: .userInitiated) { () -> AgentSessionLaunchProfile? in
            let signals: AgentLiveModelResolver.ClaudeTranscriptSignals?
            switch canonical {
            case "claude":
                signals = AgentLiveModelResolver.latestClaudeTranscriptSignals(at: resolvedTranscriptPath)
            case "codex", "traecli":
                signals = AgentLiveModelResolver.latestCodexLikeTranscriptSignals(at: resolvedTranscriptPath)
            default:
                signals = nil
            }
            guard let mode = signals?.permissionMode, mode != .defaultMode else { return nil }
            let mergedArgs = AgentLaunchFlagsExtractor.mergingPermissionMode(
                mode.rawValue,
                forAgentID: canonical,
                into: [],
                overrideExisting: true
            )
            return AgentSessionLaunchProfile(
                permissionMode: mode.rawValue,
                launchArguments: mergedArgs,
                executableOverride: nil
            )
        }.value

        if let fallbackProfile, !fallbackProfile.isEmpty {
            save(
                agentID: canonical,
                sessionID: sessionID,
                permissionMode: fallbackProfile.permissionMode,
                launchArguments: fallbackProfile.launchArguments,
                executableOverride: fallbackProfile.executableOverride,
                remoteHostKey: remoteHostKey,
                mergeWithExisting: true
            )
            return fallbackProfile
        }

        return nil
    }
}
