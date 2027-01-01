import AdeckCore
import AdeckHUD
import AppKit
import Carbon.HIToolbox
import Foundation
import GhosttyKit

/// Global text-snippet expander for AgenticLauncher.
///
/// Captures printable keyDown events in a bounded rolling buffer and expands
/// matching snippet keywords via synthetic backspaces + transient clipboard paste,
/// supporting `{cursor}` caret repositioning and local-timezone dynamic placeholders.
@MainActor
final class ALSnippetExpander {
    static let shared = ALSnippetExpander()

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var snippets: [ALSnippet] = []
    private let bufferMax = 50
    private let bufferTimeout: TimeInterval = 10
    private var buffer = ""
    private var lastKeyTime = Date.distantPast
    private var suppressCount = 0

    private init() {}

    /// Called by ALManager.start; idempotent and retries tap installation if
    /// Accessibility permission was granted after initial launch.
    func start() {
        reloadSnippets()
        installTapIfPossible()
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        tap = nil
        runLoopSource = nil
    }

    /// Reload snippets from disk and ensure the event tap is active when permitted.
    func reloadSnippets() {
        let arr = AL.consumeJSONArray(UnsafeMutablePointer(mutating: al_snippets_load()))
        snippets = arr.compactMap(ALSnippet.init(json:))
        if tap == nil {
            installTapIfPossible()
        }
    }

    // MARK: - Tap installation

    private func installTapIfPossible() {
        guard tap == nil else { return }
        let mask: CGEventMask = 1 << CGEventType.keyDown.rawValue
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: ALSnippetExpander.callback,
            userInfo: refcon
        ) else {
            return
        }
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tap = t
        runLoopSource = src
    }

    // MARK: - Event handling

    private static let callback: CGEventTapCallBack = { _, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let this = Unmanaged<ALSnippetExpander>.fromOpaque(refcon).takeUnretainedValue()
        return this.handle(type: type, event: event)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }

        // Skip our own synthetic keyDown events (only keyDown is tapped).
        if suppressCount > 0 {
            suppressCount -= 1
            return Unmanaged.passUnretained(event)
        }

        // Never capture inside secure input fields (passwords, 1Password, etc.).
        if IsSecureEventInputEnabled() {
            return Unmanaged.passUnretained(event)
        }

        // Ignore Command / Control / Option shortcut chords and clear the buffer.
        let nonShiftModifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
        if !event.flags.isDisjoint(with: nonShiftModifiers) {
            buffer.removeAll(keepingCapacity: true)
            return Unmanaged.passUnretained(event)
        }

        let now = Date()
        if now.timeIntervalSince(lastKeyTime) > bufferTimeout {
            buffer.removeAll(keepingCapacity: true)
        }
        lastKeyTime = now

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        if [51, 117, 53, 123, 124, 125, 126, 36, 76, 48].contains(keyCode) {
            buffer.removeAll(keepingCapacity: true)
            return Unmanaged.passUnretained(event)
        }

        var length: Int = 0
        var chars: [UniChar] = Array(repeating: 0, count: 4)
        event.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
        guard length > 0 else { return Unmanaged.passUnretained(event) }

        let typed = String(utf16CodeUnits: chars, count: length)
        buffer.append(typed)
        if buffer.count > bufferMax {
            buffer.removeFirst(buffer.count - bufferMax)
        }

        if let hit = snippets.first(where: { !$0.keyword.isEmpty && buffer.hasSuffix($0.keyword) }) {
            buffer.removeAll(keepingCapacity: true)
            performExpansion(hit)
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    // MARK: - Expansion

    private func performExpansion(_ snippet: ALSnippet) {
        let backspacesNeeded = max(snippet.keyword.count - 1, 0)
        let clipboard = NSPasteboard.general.string(forType: .string) ?? ""
        let result = ALSnippetPlaceholderEngine.expand(
            snippet.expansion,
            clipboard: clipboard,
            selection: ALAmbientContext.captureSelectedText(maxLength: 2_000),
            cwd: ALWorkspace.current()
        )

        DispatchQueue.main.async { [weak self] in
            self?.deliver(text: result.text, backspaces: backspacesNeeded, cursorLeftSteps: result.cursorLeftSteps)
        }
    }

    private func deliver(text: String, backspaces: Int, cursorLeftSteps: Int) {
        // Only `.keyDown` events pass through our event tap, so increment
        // `suppressCount` by 1 per synthetic keystroke (never 2).
        let source = CGEventSource(stateID: .combinedSessionState)
        for _ in 0..<backspaces {
            suppressCount += 1
            let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Delete), keyDown: true)
            let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Delete), keyDown: false)
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }

        let pb = NSPasteboard.general
        let saved = capturePasteboard(pb)
        pb.clearContents()
        pb.setString(text, forType: .string)
        pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))

        suppressCount += 1
        let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
        cmdDown?.flags = .maskCommand
        let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        cmdUp?.flags = .maskCommand
        cmdDown?.post(tap: .cghidEventTap)
        cmdUp?.post(tap: .cghidEventTap)

        if cursorLeftSteps > 0 {
            let steps = min(cursorLeftSteps, 256)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                guard let self else { return }
                let arrowSource = CGEventSource(stateID: .combinedSessionState)
                for _ in 0..<steps {
                    self.suppressCount += 1
                    let leftDown = CGEvent(keyboardEventSource: arrowSource, virtualKey: CGKeyCode(kVK_LeftArrow), keyDown: true)
                    let leftUp = CGEvent(keyboardEventSource: arrowSource, virtualKey: CGKeyCode(kVK_LeftArrow), keyDown: false)
                    leftDown?.post(tap: .cghidEventTap)
                    leftUp?.post(tap: .cghidEventTap)
                }
            }
        }

        // Restore the original clipboard marked transient so ALClipboardMonitor
        // does not re-record the restored entry.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            Self.restore(pb, from: saved)
        }
    }

    // MARK: - Pasteboard save/restore

    private struct PasteboardSnapshot {
        let types: [NSPasteboard.PasteboardType]
        let datas: [Data?]
    }

    private func capturePasteboard(_ pb: NSPasteboard) -> PasteboardSnapshot {
        let types = (pb.types ?? []).filter {
            $0.rawValue != "org.nspasteboard.TransientType" && $0.rawValue != "org.nspasteboard.AutoGeneratedType"
        }
        let datas = types.map { pb.data(forType: $0) }
        return .init(types: types, datas: datas)
    }

    private static func restore(_ pb: NSPasteboard, from snap: PasteboardSnapshot) {
        pb.clearContents()
        for (t, d) in zip(snap.types, snap.datas) {
            if let d { pb.setData(d, forType: t) }
        }
        pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    }
}

/// Local-timezone rich placeholder expander for snippets.
///
/// Supported placeholders:
/// - `{date}` / `{date:yyyy-MM-dd}` (local timezone)
/// - `{time}` / `{time:HH:mm}` (local timezone)
/// - `{clipboard}`, `{clipboard|trim}`, `{clipboard|upper}`, `{clipboard|lower}`
/// - `{selection}` (selected text from active app when available)
/// - `{cwd}`, `{git_branch}`
/// - `{uuid}`
/// - `{cursor}` (removed from output; returns trailing character count to step left)
enum ALSnippetPlaceholderEngine {
    struct ExpansionResult: Equatable, Sendable {
        let text: String
        let cursorLeftSteps: Int
    }

    private static let dateRegex = try? NSRegularExpression(pattern: #"\{date:([^}]+)\}"#)
    private static let timeRegex = try? NSRegularExpression(pattern: #"\{time:([^}]+)\}"#)

    static func expand(
        _ template: String,
        clipboard: String,
        selection: String? = nil,
        cwd: String? = nil,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> ExpansionResult {
        var result = template

        let defaultDate = formatDate(now, format: "yyyy-MM-dd", timeZone: timeZone)
        let defaultTime = formatDate(now, format: "HH:mm:ss", timeZone: timeZone)

        result = result.replacingOccurrences(of: "{date}", with: defaultDate)
        result = result.replacingOccurrences(of: "{time}", with: defaultTime)
        result = replaceFormatted(result, regex: dateRegex, now: now, timeZone: timeZone)
        result = replaceFormatted(result, regex: timeRegex, now: now, timeZone: timeZone)

        result = result.replacingOccurrences(of: "{clipboard}", with: clipboard)
        result = result.replacingOccurrences(
            of: "{clipboard|trim}",
            with: clipboard.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        result = result.replacingOccurrences(of: "{clipboard|upper}", with: clipboard.uppercased())
        result = result.replacingOccurrences(of: "{clipboard|lower}", with: clipboard.lowercased())

        if result.contains("{selection}") {
            result = result.replacingOccurrences(of: "{selection}", with: selection ?? "")
        }
        if result.contains("{cwd}") {
            result = result.replacingOccurrences(of: "{cwd}", with: cwd ?? NSHomeDirectory())
        }
        if result.contains("{git_branch}") {
            result = result.replacingOccurrences(of: "{git_branch}", with: gitBranch(in: cwd) ?? "")
        }
        while let range = result.range(of: "{uuid}") {
            result.replaceSubrange(range, with: UUID().uuidString.lowercased())
        }

        var cursorLeftSteps = 0
        if let cursorRange = result.range(of: "{cursor}") {
            let suffix = result[cursorRange.upperBound...]
            cursorLeftSteps = suffix.count
            result.removeSubrange(cursorRange)
        }

        return ExpansionResult(text: result, cursorLeftSteps: cursorLeftSteps)
    }

    private static func formatDate(_ date: Date, format: String, timeZone: TimeZone) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = timeZone
        fmt.dateFormat = format
        return fmt.string(from: date)
    }

    private static func replaceFormatted(
        _ input: String,
        regex: NSRegularExpression?,
        now: Date,
        timeZone: TimeZone
    ) -> String {
        guard let regex, input.contains("{") else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        var out = input
        for match in matches.reversed() {
            guard match.numberOfRanges >= 2,
                  let fullRange = Range(match.range(at: 0), in: out),
                  let fmtRange = Range(match.range(at: 1), in: out)
            else { continue }
            let fmt = String(out[fmtRange])
            out.replaceSubrange(fullRange, with: formatDate(now, format: fmt, timeZone: timeZone))
        }
        return out
    }

    static func gitBranch(in cwd: String?) -> String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        var dir = URL(fileURLWithPath: cwd).standardizedFileURL
        let fm = FileManager.default
        for _ in 0..<12 {
            let headURL = dir.appendingPathComponent(".git/HEAD")
            if let head = try? String(contentsOf: headURL, encoding: .utf8) {
                let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("ref: refs/heads/") {
                    return String(trimmed.dropFirst("ref: refs/heads/".count))
                }
                if trimmed.count >= 7 {
                    return String(trimmed.prefix(7))
                }
                return trimmed
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
            if !fm.fileExists(atPath: dir.path) { break }
        }
        return nil
    }
}

/// Lightweight ambient-context reader shared by Snippets and AdeckDaemon Context Chips.
enum ALAmbientContext {
    /// Snapshot of an AI Agent session actively running in the focused terminal surface.
    struct ActiveAgentSession: Equatable, Sendable {
        let sessionID: String
        let surfaceID: String
        let source: String
        let agentName: String
        let title: String
        let cwd: String?
        let status: String
        let lastUserPrompt: String?
        let lastAssistantMessage: String?

        /// Compact disambiguated label rendered in the launcher `Context:` chip.
        var chipLabel: String {
            let cleanAgent = agentName.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanTitle.isEmpty {
                return cleanAgent.isEmpty ? String(localized: "Agent Session") : cleanAgent
            }
            if cleanAgent.isEmpty {
                return cleanTitle
            }
            if cleanTitle.caseInsensitiveCompare(cleanAgent) == .orderedSame {
                if let cwd, !cwd.isEmpty {
                    let folder = URL(fileURLWithPath: cwd).lastPathComponent
                    if !folder.isEmpty {
                        return "\(cleanAgent) · \(folder)"
                    }
                }
                return cleanAgent
            }
            if cleanTitle.lowercased().hasPrefix(cleanAgent.lowercased()) {
                return cleanTitle
            }
            return "\(cleanAgent) · \(cleanTitle)"
        }
    }

    struct Snapshot: Equatable, Sendable {
        let selectedText: String?
        let clipboardText: String?
        let terminalCwd: String?
        let terminalSurfaceID: String?
        let gitBranch: String?
        let terminalTail: String?
        let sourceAppName: String?
        let activeAgentSession: ActiveAgentSession?

        init(
            selectedText: String?,
            clipboardText: String?,
            terminalCwd: String?,
            terminalSurfaceID: String? = nil,
            gitBranch: String?,
            terminalTail: String? = nil,
            sourceAppName: String?,
            activeAgentSession: ActiveAgentSession? = nil
        ) {
            self.selectedText = selectedText
            self.clipboardText = clipboardText
            self.terminalCwd = terminalCwd
            self.terminalSurfaceID = terminalSurfaceID
            self.gitBranch = gitBranch
            self.terminalTail = terminalTail
            self.sourceAppName = sourceAppName
            self.activeAgentSession = activeAgentSession
        }
    }

    /// Reads the selected text from the currently focused UI element via Accessibility
    /// without touching the system pasteboard.
    static func captureSelectedText(maxLength: Int = 4_000) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedVal = focusedRef
        else { return nil }
        let element = unsafeBitCast(focusedVal, to: AXUIElement.self)
        var selectedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selectedRef) == .success,
              let raw = selectedRef as? String
        else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > maxLength ? String(trimmed.prefix(maxLength)) : trimmed
    }

    @MainActor
    static func capture(previousApp: NSRunningApplication?, workspace: String?) -> Snapshot {
        let selected = captureSelectedText()
        let clipboardRaw = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clipboard: String? = if let clipboardRaw, !clipboardRaw.isEmpty {
            clipboardRaw.count > 4_000 ? String(clipboardRaw.prefix(4_000)) : clipboardRaw
        } else {
            nil
        }
        let parent = TerminalController.preferredParent
        let surface = (NSApp.keyWindow?.firstResponder as? Ghostty.SurfaceView)
            ?? parent?.focusedSurface
            ?? parent?.allManagedSurfaces.first
        let activeSession = surface.flatMap { detectActiveAgentSession(for: $0) }
        let terminalSurfaceID = surface?.id.uuidString
        let cwd = workspace ?? activeSession?.cwd ?? surface?.effectivePwd
        let branch = ALSnippetPlaceholderEngine.gitBranch(in: cwd)
        return Snapshot(
            selectedText: selected,
            clipboardText: clipboard,
            terminalCwd: cwd,
            terminalSurfaceID: terminalSurfaceID,
            gitBranch: branch,
            terminalTail: nil,
            sourceAppName: previousApp?.localizedName,
            activeAgentSession: activeSession
        )
    }

    @MainActor
    private static func detectActiveAgentSession(for surface: Ghostty.SurfaceView) -> ActiveAgentSession? {
        let surfaceID = surface.id.uuidString
        let remoteMeta = RemoteAccessController.shared.adeckDaemonItems.first { item in
            let sid = (item["surface_id"] as? String) ?? (item["id"] as? String)
            return sid == surfaceID
        }

        if let match = AdeckHUDManager.shared.session(forSurfaceId: surfaceID) {
            let session = match.session
            let canonicalSessionID = session.displaySessionId(sessionId: match.sessionId)
            let cwd = session.cwd ?? surface.effectivePwd
            let folder = cwd.flatMap { path -> String? in
                let name = URL(fileURLWithPath: path).lastPathComponent
                return name.isEmpty ? nil : name
            }
            let title = resolveSessionTitle(
                storedTitle: AgentSessionTitleStore.shared.title(forSessionID: match.sessionId)
                    ?? AgentSessionTitleStore.shared.title(forSessionID: canonicalSessionID),
                remoteTitle: remoteMeta?["title"] as? String,
                sessionLabel: session.sessionLabel,
                lastUserPrompt: session.lastUserPrompt,
                surfaceTitle: surface.title,
                folder: folder
            )
            let statusText: String
            switch session.status {
            case .running, .processing: statusText = "running"
            case .waitingApproval, .waitingQuestion: statusText = "waiting"
            case .errored: statusText = "error"
            case .idle: statusText = "idle"
            }
            return ActiveAgentSession(
                sessionID: canonicalSessionID,
                surfaceID: surfaceID,
                source: session.source,
                agentName: session.sourceLabel,
                title: title,
                cwd: cwd,
                status: statusText,
                lastUserPrompt: trimmedExcerpt(session.lastUserPrompt, limit: 800),
                lastAssistantMessage: trimmedExcerpt(session.lastAssistantMessage, limit: 1_200)
            )
        }

        if let meta = remoteMeta {
            let agentName = (meta["display_name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let source = (meta["source"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !agentName.isEmpty || !source.isEmpty else { return nil }
            let sessionID = ((meta["session_id"] as? String) ?? (meta["id"] as? String) ?? surfaceID)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cwd = (meta["workspace"] as? String) ?? surface.effectivePwd
            let folder = cwd.flatMap { path -> String? in
                let name = URL(fileURLWithPath: path).lastPathComponent
                return name.isEmpty ? nil : name
            }
            let title = resolveSessionTitle(
                storedTitle: AgentSessionTitleStore.shared.title(forSessionID: sessionID),
                remoteTitle: meta["title"] as? String,
                sessionLabel: nil,
                lastUserPrompt: meta["last_user_prompt"] as? String,
                surfaceTitle: surface.title,
                folder: folder
            )
            return ActiveAgentSession(
                sessionID: sessionID,
                surfaceID: surfaceID,
                source: source.isEmpty ? agentName.lowercased() : source,
                agentName: agentName.isEmpty ? source : agentName,
                title: title,
                cwd: cwd,
                status: (meta["status"] as? String ?? "").lowercased(),
                lastUserPrompt: trimmedExcerpt(meta["last_user_prompt"] as? String, limit: 800),
                lastAssistantMessage: trimmedExcerpt(meta["last_assistant_message"] as? String, limit: 1_200)
            )
        }

        return nil
    }

    static func resolveSessionTitle(
        storedTitle: String?,
        remoteTitle: String?,
        sessionLabel: String?,
        lastUserPrompt: String?,
        surfaceTitle: String?,
        folder: String?
    ) -> String {
        if let stored = storedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !stored.isEmpty {
            return stored
        }
        if let remote = remoteTitle.flatMap(AgentSessionTitleStore.usableTitle), !remote.isEmpty {
            return remote
        }
        if let label = sessionLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !label.isEmpty,
           !SessionSnapshot.isSyntheticSessionId(label) {
            return label
        }
        if let prompt = lastUserPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            let firstLine = prompt
                .split(whereSeparator: \.isNewline)
                .first
                .map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !firstLine.isEmpty {
                return firstLine.count > 60 ? String(firstLine.prefix(60)) + "…" : firstLine
            }
        }
        if let surface = surfaceTitle.flatMap(AgentSessionTitleStore.usableTitle), !surface.isEmpty {
            return surface
        }
        return folder?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func trimmedExcerpt(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > limit ? String(trimmed.prefix(limit)) + "…" : trimmed
    }
}

/// Swift-side snippet data model mirroring Zig `Snippets.Snippet`.
struct ALSnippet: Identifiable, Hashable {
    let id: String
    let name: String
    let keyword: String
    let expansion: String

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String,
              let keyword = json["keyword"] as? String,
              let expansion = json["expansion"] as? String
        else { return nil }
        self.id = id
        self.name = (json["name"] as? String) ?? id
        self.keyword = keyword
        self.expansion = expansion
    }
}

extension AL {
    /// Expand a snippet template using local timezone, clipboard, and optional ambient context.
    static func expandSnippet(
        _ expansion: String,
        clipboard: String?,
        selection: String? = nil,
        cwd: String? = nil
    ) -> String? {
        ALSnippetPlaceholderEngine.expand(
            expansion,
            clipboard: clipboard ?? "",
            selection: selection,
            cwd: cwd
        ).text
    }
}
