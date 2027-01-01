import Foundation

/// Decides whether a line typed into the AgenticLauncher should be treated as a
/// shell command (run in the Quick Terminal) rather than an AI prompt.
///
/// The heuristic mirrors what a shell would actually be able to run: shell
/// operators, explicit paths to executables, well-known builtins, or a first
/// token that resolves on `$PATH`. Per the launcher's "command-first" design,
/// anything that resolves is preferred as a command; everything else falls
/// through to the AI prompt path.
enum ALCommandDetector {
    /// Common shell builtins that won't appear on `$PATH` but are valid commands.
    private static let builtins: Set<String> = [
        "cd", "export", "source", ".", "alias", "unalias", "unset", "set",
        "pushd", "popd", "dirs", "env", "exec", "eval", "echo", "printf",
        "pwd", "kill", "jobs", "fg", "bg", "wait", "history", "which",
        "type", "command", "trap", "read", "let", "local", "return", "exit",
    ]

    /// Cache of PATH lookups keyed by the first token, since `refresh()` runs on
    /// every keystroke. Bounded to prevent unbounded memory growth.
    private static var pathCache: [String: Bool] = [:]
    private static let pathCacheLimit = 512
    private static let cacheLock = NSLock()

    /// Returns true when `line` looks like something a shell can execute.
    static func isLikelyCommand(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // A leading "/" is reserved for the skill picker, not an absolute path.
        if trimmed.hasPrefix("/") { return false }

        // The first whitespace-delimited token drives command classification.
        let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let first = tokens.first else { return false }

        // Relative executable invocations (`./script.sh`, `../tool`) are
        // unambiguously shell commands even when the app's process CWD differs
        // from the launcher's selected working directory.
        if (first.hasPrefix("./") && first.count > 2) || (first.hasPrefix("../") && first.count > 3) {
            return true
        }

        // Explicit path forms (home-relative or containing a slash).
        if first.hasPrefix("~/") || first.contains("/") {
            return isExecutableFile(expandTilde(first))
        }

        // Environment variable assignment prefix like `FOO=bar cmd`.
        if isEnvAssignment(first) { return true }

        // Known shell builtins.
        if builtins.contains(first) { return true }

        // Common English question/prompt starters that collide with obscure
        // `/usr/bin` binaries (`what`, `who`, `write`) stay in AI mode when
        // followed by prose rather than flags or paths.
        if isProseCollidingCommand(first: first, tokens: tokens) {
            return false
        }

        // Resolve the first token against $PATH before checking operators so
        // natural-language prompts like "compare A & B" or "why is x > 5?"
        // stay in AI mode instead of being misrouted to Terminal.
        if existsOnPath(first) { return true }

        // Strong multi-character shell chaining syntax only when unambiguous.
        return containsStrongShellSyntax(trimmed)
    }

    private static func isProseCollidingCommand(first: String, tokens: [String]) -> Bool {
        guard tokens.count >= 2 else { return false }
        let second = tokens[1]
        let lowerSecond = second.lowercased()
        switch first {
        case "what":
            // `/usr/bin/what` takes `-s` or file paths; English "what is/does/are..." is AI prose.
            return !second.hasPrefix("-") && !second.contains("/") && !second.hasPrefix(".")
        case "who":
            // Keep `who -a` and `who am i`; treat "who is/are/wrote..." as AI prose.
            if second.hasPrefix("-") { return false }
            if tokens.count == 3 && lowerSecond == "am" && tokens[2].lowercased() == "i" { return false }
            return true
        case "write":
            // `/usr/bin/write user [tty]`; treat "write a/an/the/me/tests..." or 3+ word prose as AI.
            let proseStarters: Set<String> = ["a", "an", "the", "me", "my", "some", "this", "that", "unit", "tests", "code"]
            return proseStarters.contains(lowerSecond) || tokens.count >= 4
        default:
            return false
        }
    }

    private static func isEnvAssignment(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "="), eq != token.startIndex else { return false }
        let name = token[..<eq]
        guard let firstChar = name.first, firstChar.isLetter || firstChar == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private static func containsStrongShellSyntax(_ s: String) -> Bool {
        let strongOperators = ["&&", "||", ">>", "$(", "2>&1", "|&"]
        for op in strongOperators where s.contains(op) { return true }
        return false
    }

    private static func expandTilde(_ path: String) -> String {
        if path == "~" { return FileManager.default.homeDirectoryForCurrentUser.path }
        if path.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(String(path.dropFirst(2))).path
        }
        return path
    }

    private static func isExecutableFile(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return false }
        return fm.isExecutableFile(atPath: path)
    }

    private static func existsOnPath(_ token: String) -> Bool {
        cacheLock.lock()
        if let hit = pathCache[token] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let pathEnv = ProcessInfo.processInfo.environment["PATH"]
            ?? "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        var found = false
        for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
            let candidate = (String(dir) as NSString).appendingPathComponent(token)
            if isExecutableFile(candidate) {
                found = true
                break
            }
        }

        cacheLock.lock()
        if pathCache.count >= pathCacheLimit {
            pathCache.removeAll(keepingCapacity: true)
        }
        pathCache[token] = found
        cacheLock.unlock()
        return found
    }
}
