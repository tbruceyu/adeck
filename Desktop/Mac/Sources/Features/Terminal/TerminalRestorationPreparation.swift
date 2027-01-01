import AdeckCore
import AppKit
import Foundation

/// A resume target captured from saved state, never resolved from agent history.
struct TerminalRestoredAgentSession: Sendable, Equatable {
    let agentID: String
    let sessionID: String
    let command: String
    let wasAgentRunningAtSave: Bool
    let launchArguments: [String]
    let executableOverride: String?
    let permissionMode: String?

    init?(
        agentID: String?,
        sessionID: String?,
        title: String? = nil,
        wasAgentRunningAtSave: Bool = false,
        launchArguments: [String] = [],
        executableOverride: String? = nil,
        permissionMode: String? = nil
    ) {
        guard let rawAgentID = agentID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawAgentID.isEmpty,
              let sessionID = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !SessionSnapshot.isSyntheticSessionId(sessionID),
              !Ghostty.Shell.containsControlCharacters(sessionID) else {
            return nil
        }
        let canonical = AgentResumeCommand.canonicalAgentID(rawAgentID)
        let mergedArgs = AgentLaunchFlagsExtractor.mergingPermissionMode(
            permissionMode,
            forAgentID: canonical,
            into: launchArguments
        )
        guard let command = AgentResumeCommand.buildCommand(
            agentID: canonical,
            sessionID: sessionID,
            extraArguments: mergedArgs,
            executableOverride: executableOverride
        ), !Ghostty.Shell.containsControlCharacters(command) else {
            return nil
        }
        _ = title // Retained parameter for call-site compatibility; empty titles are allowed.
        self.agentID = canonical
        self.sessionID = sessionID
        self.command = command
        self.wasAgentRunningAtSave = wasAgentRunningAtSave
        self.launchArguments = mergedArgs
        self.executableOverride = executableOverride
        self.permissionMode = permissionMode
    }

    func commandIfIdle(processExited: Bool, isWaitingForInput: Bool) -> String? {
        guard !processExited, isWaitingForInput else { return nil }
        return command
    }
}

/// Decode and normalize saved terminal data without constructing AppKit views or PTYs.
struct TerminalSurfaceRestorationSnapshot: Decodable, Sendable {
    let uuidString: String
    let workingDirectory: String?
    let title: String?
    let isUserSetTitle: Bool
    let history: [PersistedHistoryItem]
    let scrollback: String
    let savedAtSecs: Int64?
    let resumeAgentID: String?
    let resumeSessionID: String?
    let wasAgentRunningAtSave: Bool
    let resumeLaunchArguments: [String]
    let resumeExecutableOverride: String?
    let resumePermissionMode: String?

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Ghostty.SurfaceView.CodingKeys.self)
        uuidString = try container.decode(String.self, forKey: .uuid)
        workingDirectory = try container.decode(String?.self, forKey: .pwd)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        isUserSetTitle = try container.decodeIfPresent(Bool.self, forKey: .isUserSetTitle) ?? false
        history = (try? container.decodeIfPresent([PersistedHistoryItem].self, forKey: .commandHistory)) ?? []
        savedAtSecs = try? container.decodeIfPresent(Int64.self, forKey: .restoreSavedAtSecs)
        resumeAgentID = try? container.decodeIfPresent(String.self, forKey: .resumeAgentID)
        resumeSessionID = try? container.decodeIfPresent(String.self, forKey: .resumeSessionID)
        wasAgentRunningAtSave = (try? container.decodeIfPresent(Bool.self, forKey: .wasAgentRunningAtSave)) ?? false
        let rawLaunchArguments = (try? container.decodeIfPresent([String].self, forKey: .resumeLaunchArguments)) ?? []
        resumeLaunchArguments = AgentLaunchFlagsExtractor.deduplicateArguments(rawLaunchArguments)
        resumeExecutableOverride = try? container.decodeIfPresent(String.self, forKey: .resumeExecutableOverride)
        resumePermissionMode = try? container.decodeIfPresent(String.self, forKey: .resumePermissionMode)

        let styled = try? container.decodeIfPresent(String.self, forKey: .scrollbackVT)
        let plain = (try? container.decodeIfPresent(String.self, forKey: .scrollback)) ?? ""
        var output = styled ?? plain
        // The VT parser needs CRLF for plaintext snapshots. Styled snapshots already use it.
        if styled == nil {
            output = output.replacingOccurrences(of: "\n", with: "\r\n")
        }
        if !output.isEmpty && output.utf8.last != 0x0A { output += "\r\n" }
        scrollback = output + "\u{1B}[0m"
    }
}

/// A sendable preparation result; actual terminal creation remains on the main actor.
struct PreparedTerminalTabRestoration: Sendable {
    let data: Data
    let surfaces: [TerminalSurfaceRestorationSnapshot]

    init(payload: SessionPersistence.JSONValue) throws {
        try Task.checkCancellation()
        data = try JSONEncoder().encode(payload)
        let records = payload.objectValue?["surfaceTree"]?.objectValue?["root"]?.surfaceRecords ?? []
        surfaces = try records.map { record in
            try Task.checkCancellation()
            return try JSONDecoder().decode(
                TerminalSurfaceRestorationSnapshot.self,
                from: JSONEncoder().encode(SessionPersistence.JSONValue.object(record)))
        }
        guard Set(surfaces.map(\.uuidString)).count == surfaces.count else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [], debugDescription: "Duplicate restored surface identifier"))
        }
    }

    @MainActor
    func materialize(using views: [String: Ghostty.SurfaceView]) throws -> TerminalRestorableState {
        let decoder = JSONDecoder()
        // Reuse the views created one at a time instead of decoding a second set of PTYs.
        decoder.userInfo[SplitTreeDecodingContext.viewFactoryKey] = { (surfaceDecoder: any Decoder) throws -> Ghostty.SurfaceView in
            let container = try surfaceDecoder.container(keyedBy: Ghostty.SurfaceView.CodingKeys.self)
            let uuid = try container.decode(String.self, forKey: .uuid)
            guard let view = views[uuid] else {
                throw DecodingError.dataCorruptedError(
                    forKey: .uuid, in: container, debugDescription: "Restored surface is unavailable")
            }
            return view
        }
        return try decoder.decode(TerminalRestorableState.self, from: data)
    }
}

/// Manages one-shot `Control+P` quick recall of a restored agent resume command
/// at a freshly restored shell prompt:
/// - 1st `^P` inserts the resume command into the empty prompt (without running it).
/// - 2nd `^P` clears the inserted command and passes `^P` through to the shell so
///   the shell recalls its actual previous (`last`) command, then disarms so all
///   subsequent history navigation behaves identically to a normal shell.
/// - `^N` right after the 1st `^P` clears the inserted command back to an empty
///   prompt and re-arms.
struct RestoredResumeQuickRecall: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case disarmed
        case armed(command: String)
        case inserted(command: String)
    }

    enum KeyIntent: Equatable, Sendable {
        case controlP
        case controlN
        case submitOrInterrupt
        case otherInput

        private static let relevantModifiers: NSEvent.ModifierFlags = [
            .command,
            .control,
            .option,
            .shift,
        ]
        /// ANSI virtual key codes for macOS keyboards (used as IME-safe fallbacks).
        private static let pKeyCode: UInt16 = 35
        private static let nKeyCode: UInt16 = 45
        private static let cKeyCode: UInt16 = 8
        private static let dKeyCode: UInt16 = 2
        private static let returnKeyCode: UInt16 = 36
        private static let keypadEnterKeyCode: UInt16 = 76

        /// Maps an AppKit key-down event into a quick-recall intent.
        /// Returns `nil` for Command-modified shortcuts so window/app chords
        /// (such as tab switching or Copy) do not disturb the staged state.
        static func from(event: NSEvent) -> KeyIntent? {
            guard event.type == .keyDown else { return nil }
            return from(
                modifiers: event.modifierFlags,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                keyCode: event.keyCode
            )
        }

        static func from(
            modifiers: NSEvent.ModifierFlags,
            charactersIgnoringModifiers: String?,
            keyCode: UInt16
        ) -> KeyIntent? {
            let flags = modifiers.intersection(relevantModifiers)
            if flags.contains(.command) {
                return nil
            }

            if flags == .control {
                if let letter = normalizedASCIILetter(
                    charactersIgnoringModifiers: charactersIgnoringModifiers,
                    keyCode: keyCode
                ) {
                    switch letter {
                    case "p": return .controlP
                    case "n": return .controlN
                    case "c", "d": return .submitOrInterrupt
                    default: break
                    }
                }
                return .otherInput
            }

            if flags.isEmpty {
                if keyCode == returnKeyCode || keyCode == keypadEnterKeyCode
                    || charactersIgnoringModifiers == "\r"
                    || charactersIgnoringModifiers == "\n" {
                    return .submitOrInterrupt
                }
            }

            return .otherInput
        }

        private static func normalizedASCIILetter(
            charactersIgnoringModifiers: String?,
            keyCode: UInt16
        ) -> Character? {
            if let reported = charactersIgnoringModifiers,
               reported.count == 1,
               let ch = reported.first,
               ch.isASCII,
               ch.isLetter {
                return Character(ch.lowercased())
            }
            if let ascii = KeyboardLayout.asciiCapableCharacter(forKeyCode: keyCode),
               ascii.isASCII,
               ascii.isLetter {
                return Character(ascii.lowercased())
            }
            switch keyCode {
            case pKeyCode: return "p"
            case nKeyCode: return "n"
            case cKeyCode: return "c"
            case dKeyCode: return "d"
            default: return nil
            }
        }
    }

    enum Action: Equatable, Sendable {
        case passThrough
        case insertResumeCommand(String)
        case clearAndPassThrough
        case clearOnly
    }

    /// Control-U (`0x15`) clears the current input line in zsh, bash, and fish
    /// when the cursor is at the end of the freshly inserted command.
    static let clearLineControlSequence = "\u{15}"

    private(set) var phase: Phase = .disarmed
    private var hasTypedSinceArmed = false

    var isArmed: Bool {
        if case .armed = phase { return true }
        return false
    }

    var isStagedInPrompt: Bool {
        if case .inserted = phase { return true }
        return false
    }

    mutating func arm(command: String?) {
        guard let trimmed = command?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !Ghostty.Shell.containsControlCharacters(trimmed) else {
            disarm()
            return
        }
        phase = .armed(command: trimmed)
        hasTypedSinceArmed = false
    }

    mutating func disarm() {
        phase = .disarmed
        hasTypedSinceArmed = false
    }

    mutating func handle(
        intent: KeyIntent,
        isAtEmptyPrompt: Bool,
        isWaitingForInput: Bool,
        isShellForeground: Bool,
        hasExecutedCommand: Bool
    ) -> Action {
        if hasExecutedCommand {
            disarm()
            return .passThrough
        }

        switch phase {
        case .disarmed:
            return .passThrough

        case .armed(let command):
            switch intent {
            case .controlP:
                // When shell integration reports prompt state (`isWaitingForInput`),
                // trust `isAtEmptyPrompt` strictly so typing a prefix still runs
                // shell prefix-history search. When shell integration is unavailable,
                // fall back to checking that a known shell is foreground and no
                // non-empty text has been typed yet.
                let canInsert = isAtEmptyPrompt
                    || (!isWaitingForInput && isShellForeground && !hasTypedSinceArmed)
                guard canInsert else { return .passThrough }
                phase = .inserted(command: command)
                return .insertResumeCommand(command)

            case .controlN:
                return .passThrough

            case .submitOrInterrupt:
                if !isAtEmptyPrompt && (isWaitingForInput || hasTypedSinceArmed) {
                    disarm()
                } else {
                    hasTypedSinceArmed = false
                }
                return .passThrough

            case .otherInput:
                hasTypedSinceArmed = true
                return .passThrough
            }

        case .inserted(let command):
            switch intent {
            case .controlP:
                disarm()
                if isWaitingForInput || isShellForeground {
                    return .clearAndPassThrough
                }
                return .passThrough

            case .controlN:
                if isWaitingForInput || isShellForeground {
                    phase = .armed(command: command)
                    hasTypedSinceArmed = false
                    return .clearOnly
                }
                disarm()
                return .passThrough

            case .submitOrInterrupt, .otherInput:
                disarm()
                return .passThrough
            }
        }
    }
}
