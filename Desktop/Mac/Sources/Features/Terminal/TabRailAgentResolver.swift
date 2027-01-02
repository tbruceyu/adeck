#if os(macOS)
import AdeckCore
import AdeckHUD
import AppKit
import Foundation

/// Single-place visual status priority for a left-sidebar tab row or compact tile.
///
/// Enforces mutual exclusion so a row never shows competing badges or duplicate
/// spinners (e.g. a corner dot AND a title spinner for the same state).
enum TabRailVisualStatus: Equatable, Sendable {
    /// Waiting for user approval or input (bottom-left red corner dot).
    case attention
    /// Unseen background Agent normal completion (bottom-left green corner dot).
    case completed
    /// Unseen terminal BEL notification (bottom-left yellow/amber corner dot).
    case bell
    /// Actively thinking or running tools (calm 3-dot whisper wave directly below icon).
    case working
    /// Idle Agent tab sleeping with reclaimed PTY resources (dimmed icon + bottom-left indigo moon badge).
    case hibernated
    /// Deferred session-restore tab whose PTY has not materialized yet (dimmed icon + bottom-left muted clock badge).
    case restoredDeferred
    /// Live idle tab with a user-assigned tab color (subtle bottom-left colored corner dot).
    case tabColorAccent
    /// Live idle tab with no active alerts (pure identity icon only).
    case idle

    static func resolve(
        hasAgentAttention: Bool,
        hasBell: Bool,
        hasUnseenAgentCompletion: Bool,
        executionStatus: AgentTabExecutionStatus?,
        residencyState: WindowTabsModel.Tab.ResidencyState,
        tabColor: TerminalTabColor
    ) -> TabRailVisualStatus {
        if hasAgentAttention || executionStatus == .waiting {
            return .attention
        }
        if hasUnseenAgentCompletion {
            return .completed
        }
        if hasBell {
            return .bell
        }
        if executionStatus == .working {
            return .working
        }
        switch residencyState {
        case .hibernated:
            return .hibernated
        case .restoredDeferred:
            return .restoredDeferred
        case .live:
            return tabColor == .none ? .idle : .tabColorAccent
        }
    }
}

/// Hook-free identity and OSC execution-status resolution for left-sidebar tabs.
///
/// Resolves each surface's canonical Agent source across four ordered layers:
/// 1. Visual Agent presentation (`creating` / `session` / `streamingSession`)
/// 2. Active hook session (when Agent Hooks are enabled, including SSH remote hooks)
/// 3. Local PTY foreground process (`tcgetpgrp` + `proc_pidpath` + `KERN_PROCARGS2`),
///    cached per `(surfaceID, foregroundPID)` so steady-state polls are O(1)
/// 4. Conservative remote OSC title branding fallback (SSH sessions without hooks)
///
/// Also infers live `.working` / `.waiting` status from native CLI OSC title glyphs
/// (Claude braille spinners, Codex quarter-circles, Cursor trailing statuses) when
/// hooks are disabled, and strips those glyphs from rail row text so status is shown
/// once on the leading icon badge.
@MainActor
enum TabRailAgentResolver {
    private struct ForegroundCacheEntry {
        let pid: Int
        let source: String?
    }

    private static var foregroundCache: [UUID: ForegroundCacheEntry] = [:]
    private static let maxCacheEntries = 256

    /// Resolves the canonical Agent brand source for a visual Agent presentation.
    static func visualAgentSource(for presentation: TerminalVisualAgentPresentation?) -> String? {
        guard let presentation else { return nil }
        switch presentation {
        case .creating(let draft):
            return normalizedCanonicalSource(draft.selectedAgentID)
        case .session(let binding):
            return normalizedCanonicalSource(binding.record.source.id)
        case .streamingSession(let binding):
            return normalizedCanonicalSource(binding.sourceID)
        }
    }

    /// Resolves the canonical Agent brand source for a live terminal surface,
    /// working seamlessly whether Agent Hooks are enabled or disabled.
    static func resolveAgentSource(
        for surface: Ghostty.SurfaceView,
        hookSource: String?
    ) -> String? {
        guard !surface.processExited else {
            foregroundCache.removeValue(forKey: surface.id)
            return nil
        }

        if let normalizedHook = normalizedCanonicalSource(hookSource) {
            return normalizedHook
        }

        if let processSource = foregroundProcessAgentSource(for: surface) {
            return processSource
        }

        if case .remote = surface.sshConnectionState {
            return inferredAgentSource(fromRemoteTitle: surface.title)
        }

        return nil
    }

    /// Returns the foreground Agent source inferred purely from the surface's
    /// live local PTY process group, using an O(1) cache keyed by foreground PID.
    static func foregroundProcessAgentSource(for surface: Ghostty.SurfaceView) -> String? {
        guard let model = surface.surfaceModel,
              let pid = model.foregroundPID,
              pid > 0 else {
            foregroundCache.removeValue(forKey: surface.id)
            return nil
        }

        if let cached = foregroundCache[surface.id], cached.pid == pid {
            return cached.source
        }

        let resolved = computeForegroundAgentSource(
            pid: pid,
            executablePath: model.foregroundExecutablePath
        )

        if foregroundCache.count >= maxCacheEntries {
            foregroundCache.removeAll(keepingCapacity: true)
        }
        foregroundCache[surface.id] = ForegroundCacheEntry(pid: pid, source: resolved)
        return resolved
    }

    /// Clears cached PID resolution for a closed surface.
    static func invalidateCache(forSurfaceID surfaceID: UUID) {
        foregroundCache.removeValue(forKey: surfaceID)
    }

    private static func computeForegroundAgentSource(
        pid: Int,
        executablePath: String?
    ) -> String? {
        if let executablePath, CLIProcessResolver.isInteractiveShell(executablePath) {
            return nil
        }
        if let executablePath,
           (executablePath as NSString).lastPathComponent.lowercased() == "ssh" {
            return nil
        }

        if let direct = CLIProcessResolver.currentAgentSource(
            activeHookSource: nil,
            foregroundPID: pid,
            foregroundExecutablePath: executablePath
        ) {
            return normalizedCanonicalSource(direct)
        }

        // Runtime-wrapped CLIs (node/bun/python/uv/login) expose the agent name
        // inside argv via KERN_PROCARGS2 or on a member of the foreground group.
        let groupIdentities = Ghostty.Surface.processIdentitiesByGroup([pid])[pid] ?? []
        if !groupIdentities.isEmpty {
            return resolveAgentSource(fromProcessIdentities: groupIdentities)
        }
        if let single = Ghostty.Surface.processIdentity(forPID: pid) {
            return resolveAgentSource(fromProcessIdentities: [single])
        }
        return nil
    }

    /// Pure process-group matcher for hook-free Agent detection (directly unit-testable).
    nonisolated static func resolveAgentSource(
        fromProcessIdentities identities: [Ghostty.Surface.ProcessIdentity]
    ) -> String? {
        for identity in identities {
            let exePath = identity.executablePath ?? ""
            let lowerBase = (exePath as NSString).lastPathComponent.lowercased()
            if lowerBase == "ssh" || CLIProcessResolver.isInteractiveShell(exePath) {
                continue
            }
            if CLIProcessResolver.isCodexAppServerDaemon(arguments: identity.arguments)
                || CLIProcessResolver.isTraeCliAppServer(arguments: identity.arguments) {
                continue
            }
            if let source = CLIProcessResolver.currentAgentSource(
                activeHookSource: nil,
                foregroundPID: identity.pid,
                foregroundExecutablePath: identity.executablePath,
                foregroundArguments: identity.arguments
            ), let canonical = normalizedCanonicalSource(source) {
                return canonical
            }
        }
        return nil
    }

    /// Normalizes a raw source or resumeAgentID into `AgentBrandIcon`'s canonical
    /// identifier, returning `nil` for empty strings.
    nonisolated static func normalizedCanonicalSource(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let canonical = AgentBrandIcon.canonicalSource(for: trimmed)
        return canonical.isEmpty ? nil : canonical
    }

    /// Conservative brand-name matcher used ONLY for SSH remote surfaces when
    /// hooks are disabled (since local `tcgetpgrp` only sees `ssh`).
    nonisolated static func inferredAgentSource(fromRemoteTitle rawTitle: String) -> String? {
        let cleaned = railRowDisplayTitle(rawTitle)
        let lower = cleaned.lowercased()
        guard !lower.isEmpty else { return nil }

        let brandRules: [(needle: String, source: String)] = [
            ("claude code", "claude"),
            ("cursor agent", "cursor"),
            ("cursor cli", "cursor"),
            ("antigravity", "antigravity"),
            ("gemini cli", "gemini"),
            ("opencode", "opencode"),
            ("trae cli", "trae"),
            ("codex", "codex"),
        ]
        for rule in brandRules {
            if lower == rule.needle
                || lower.hasPrefix("\(rule.needle) ")
                || lower.hasPrefix("\(rule.needle)(")
                || lower.hasPrefix("\(rule.needle):")
                || lower.hasPrefix("\(rule.needle) -")
                || lower.hasSuffix(" - \(rule.needle)") {
                return rule.source
            }
        }
        return nil
    }

    // MARK: - Native OSC Execution Status Inference & Rail Title De-duplication

    /// Infers `.working` or `.waiting` from native CLI OSC title indicators
    /// (Claude braille spinners, Codex quarter-circles, Cursor trailing statuses)
    /// so tabs still show the under-icon 3-dot working wave even with Hooks disabled.
    nonisolated static func inferredNativeExecutionStatus(from rawTitle: String) -> AgentTabExecutionStatus? {
        let stripped = rawTitle.strippingNotificationBellPrefix
        let parsed = parseHostTitle(stripped)
        let localTitle = parsed.host != nil ? parsed.path : stripped
        let hoisted = localTitle.hoistingTrailingAgentStatusPrefix
        let prefix = hoisted.leadingStatusGlyphPrefix
        guard !prefix.isEmpty else { return nil }

        for scalar in prefix.unicodeScalars where isWaitingStatusScalar(scalar) {
            return .waiting
        }
        for scalar in prefix.unicodeScalars where isWorkingStatusScalar(scalar) {
            return .working
        }
        return nil
    }

    /// Combines hook/streaming execution status with hook-free native OSC status.
    nonisolated static func effectiveExecutionStatus(
        for rawTitle: String,
        hookExecutionStatus: AgentTabExecutionStatus?
    ) -> AgentTabExecutionStatus? {
        if let hookExecutionStatus {
            return hookExecutionStatus
        }
        return inferredNativeExecutionStatus(from: rawTitle)
    }

    /// Formats a clean left-rail row title with leading/trailing native CLI
    /// status glyphs stripped (braille spinners, `◐◓◑◒`, `✳`, `●`, Cursor
    /// `" - ⏳ Working ..."`, `" - ✅ Ready"`, `"🔔 "`) so the row relies on
    /// the leading icon's under-icon dots / bottom-left corner dot as its single status signal.
    nonisolated static func railRowDisplayTitle(
        _ rawTitle: String,
        agentSessionTitle: String? = nil
    ) -> String {
        let stripped = rawTitle.strippingNotificationBellPrefix
        let parsed = parseHostTitle(stripped)
        let localTitle = parsed.host != nil ? parsed.path : stripped
        let hoisted = localTitle.hoistingTrailingAgentStatusPrefix
        let candidate: String
        if let agentTitle = agentSessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !agentTitle.isEmpty {
            candidate = agentTitle
        } else {
            candidate = hoisted
        }
        return strippingKnownAgentStatusPrefix(from: candidate)
    }

    /// Strips ONLY known CLI execution/settled status glyphs (followed by a space)
    /// from the front of a rail title, preserving arbitrary punctuation like `*` or `-`.
    nonisolated static func strippingKnownAgentStatusPrefix(from title: String) -> String {
        var result = title
        while result.count > 2,
              let first = result.first,
              let secondIndex = result.index(result.startIndex, offsetBy: 1, limitedBy: result.endIndex),
              result[secondIndex] == " ",
              isKnownAgentStatusCharacter(first) {
            result.removeFirst(2)
        }
        let trimmed = result.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? title : trimmed
    }

    private nonisolated static func isWorkingStatusScalar(_ scalar: Unicode.Scalar) -> Bool {
        // Braille patterns U+2800...U+28FF (Claude Code, Codex, Gemini, OpenCode spinners)
        if (0x2800...0x28FF).contains(scalar.value) {
            return true
        }
        switch scalar.value {
        case 0x25D0, 0x25D1, 0x25D2, 0x25D3, // ◐ ◑ ◒ ◓
             0x25CC,                         // ◌ (Cursor Queued)
             0x23F3,                         // ⏳
             0x1F504:                        // 🔄
            return true
        default:
            return false
        }
    }

    private nonisolated static func isWaitingStatusScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x25CF, // ● (waiting / confirmation)
             0x1F510, // 🔐
             0x2753:  // ❓
            return true
        default:
            return false
        }
    }

    private nonisolated static func isKnownAgentStatusCharacter(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            if isWorkingStatusScalar(scalar) || isWaitingStatusScalar(scalar) {
                return true
            }
            switch scalar.value {
            case 0x2733, // ✳ (Claude Code idle)
                 0x23FA, // ⏺ (Claude Code settled)
                 0x2705, // ✅
                 0x2713, // ✓
                 0x2714, // ✔
                 0x1F514: // 🔔
                return true
            default:
                continue
            }
        }
        return false
    }

    /// Lightweight host prefix parser mirroring `TabRow.parseHostTitle` without
    /// MainActor isolation so pure title helpers can stay `nonisolated`.
    private nonisolated static func parseHostTitle(_ title: String) -> (host: String?, path: String) {
        let trimmed = title.strippingBellPrefix
        guard let atIdx = trimmed.firstIndex(of: "@") else {
            return (nil, title)
        }
        let afterAt = trimmed.index(after: atIdx)
        guard afterAt < trimmed.endIndex,
              let colonIdx = trimmed[afterAt...].firstIndex(of: ":") else {
            return (nil, title)
        }
        let user = trimmed[..<atIdx]
        let host = trimmed[afterAt..<colonIdx]
        guard !user.isEmpty, !host.isEmpty,
              !user.contains(" "), !user.contains("/"),
              !host.contains(" "), !host.contains("/") else {
            return (nil, title)
        }
        let pathStart = trimmed.index(after: colonIdx)
        let path = pathStart < trimmed.endIndex ? String(trimmed[pathStart...]) : "~"
        return (String(host), path.isEmpty ? "~" : path)
    }
}
#endif
