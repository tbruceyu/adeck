import Darwin
import Foundation
import GhosttyKit

extension Ghostty {
    /// Represents a single surface within Ghostty.
    ///
    /// NOTE(mitchellh): This is a work-in-progress class as part of a general refactor
    /// of our Ghostty data model. At the time of writing there's still a ton of surface
    /// functionality that is not encapsulated in this class. It is planned to migrate that
    /// all over.
    ///
    /// Wraps a `ghostty_surface_t`
    final class Surface: Sendable {
        struct ProcessIdentity {
            let pid: Int
            let executablePath: String?
            let arguments: [String]
            let terminalEnvironment: [String: String]

            init(
                pid: Int,
                executablePath: String?,
                arguments: [String],
                terminalEnvironment: [String: String] = [:]
            ) {
                self.pid = pid
                self.executablePath = executablePath
                self.arguments = arguments
                self.terminalEnvironment = terminalEnvironment
            }
        }

        /// A surface is sendable because it is just a reference type. Using the surface in parameters
        /// may be unsafe but the value itself is safe to send across threads.
        nonisolated(unsafe) private let surface: ghostty_surface_t

        /// Read the underlying C value for this surface. This is unsafe because the value will be
        /// freed when the Surface class is deinitialized.
        var unsafeCValue: ghostty_surface_t {
            surface
        }

        /// Initialize from the C structure.
        init(cSurface: ghostty_surface_t) {
            self.surface = cSurface
        }

        deinit {
            guard !Thread.isMainThread else {
                // The surface remains registered with the app and holds unretained
                // userdata until it is freed. When already on the main thread, free
                // it synchronously so teardown completes before we disappear.
                ghostty_surface_free(surface)
                return
            }
            // deinit is not guaranteed to happen on the main actor and our API
            // calls into libghostty must happen there so we capture the surface
            // value so we don't capture `self` and then we detach it in a task.
            // We can't wait for the task to succeed so this will happen sometime
            // but that's okay.
            let surface = self.surface
            Task.detached { @MainActor in
                ghostty_surface_free(surface)
            }
        }

        /// Send text to the terminal using paste semantics. This doesn't send key events, so keyboard
        /// shortcuts and other encodings do not take effect. Bracketed paste framing is applied when
        /// the terminal has enabled it.
        @MainActor
        func sendText(_ text: String) {
            let len = text.utf8CString.count
            if len == 0 { return }

            text.withCString { ptr in
                // len includes the null terminator so we do len - 1
                ghostty_surface_text(surface, ptr, UInt(len - 1))
            }
        }

        /// Omit the next matching command execution from this surface's command history
        /// and the shared completion LRU (used by automatic agent session resume).
        @MainActor
        func suppressNextCommandHistory(_ command: String) {
            let len = command.utf8CString.count
            if len <= 1 { return }

            command.withCString { ptr in
                ghostty_surface_suppress_next_command_history(surface, ptr, UInt(len - 1))
            }
        }

        /// Paste text into the terminal as if it came from the clipboard. Unlike `sendText`, this
        /// honors paste protection, so unsafe text (e.g. containing newlines) prompts for
        /// confirmation first. Use this for text from external sources such as drag and drop.
        @MainActor
        func pasteText(_ text: String) {
            let len = text.utf8CString.count
            if len <= 1 { return }

            text.withCString { ptr in
                // len includes the null terminator so we do len - 1
                ghostty_surface_paste_text(surface, ptr, UInt(len - 1))
            }
        }

        /// Returns the modifiers that participate in text translation for key
        /// events on this surface. This honors configuration such as
        /// `macos-option-as-alt`, which may exclude option from translation.
        ///
        /// - Parameter mods: The full set of modifiers for the key event.
        /// - Returns: The subset of `mods` to use for keyboard layout translation.
        @MainActor
        func keyTranslationMods(_ mods: Input.Mods) -> Input.Mods {
            Input.Mods(cMods: ghostty_surface_key_translation_mods(surface, mods.cMods))
        }

        /// Send a key event to the terminal.
        ///
        /// This sends the full key event including modifiers, action type, and text to the terminal.
        /// Unlike `sendText`, this method processes keyboard shortcuts, key bindings, and terminal
        /// encoding based on the complete key event information.
        ///
        /// - Parameter event: The key event to send to the terminal
        @MainActor
        func sendKeyEvent(_ event: Input.KeyEvent) {
            event.withCValue { cEvent in
                ghostty_surface_key(surface, cEvent)
            }
        }

        /// Check if a key event matches a keybinding.
        ///
        /// This checks whether the given key event would trigger a keybinding in the terminal.
        /// If it matches, returns the binding flags indicating properties of the matched binding.
        ///
        /// - Parameter event: The key event to check
        /// - Returns: The binding flags if a binding matches, or nil if no binding matches
        @MainActor
        func keyIsBinding(_ event: ghostty_input_key_s) -> Input.BindingFlags? {
            var flags = ghostty_binding_flags_e(0)
            guard ghostty_surface_key_is_binding(surface, event, &flags) else { return nil }
            return Input.BindingFlags(cFlags: flags)
        }

        /// See `keyIsBinding(_ event: ghostty_input_key_s)`.
        @MainActor
        func keyIsBinding(_ event: Input.KeyEvent) -> Input.BindingFlags? {
            event.withCValue { keyIsBinding($0) }
        }

        /// Whether the terminal has captured mouse input.
        ///
        /// When the mouse is captured, the terminal application is receiving mouse events
        /// directly rather than the host system handling them. This typically occurs when
        /// a terminal application enables mouse reporting mode.
        @MainActor
        var mouseCaptured: Bool {
            ghostty_surface_mouse_captured(surface)
        }

        /// Whether shell integration reports that the terminal is waiting for input.
        /// Unknown semantic state is treated as busy by the core.
        @MainActor
        var isWaitingForInput: Bool {
            ghostty_surface_is_waiting_for_input(surface)
        }

        /// Whether shell integration confirms an empty prompt, safe for command injection.
        @MainActor
        var isAtEmptyPrompt: Bool {
            ghostty_surface_is_at_empty_prompt(surface)
        }

        /// The PID of the foreground process group attached to the PTY.
        @MainActor
        var foregroundPID: Int? {
            let pid = ghostty_surface_foreground_pid(surface)
            guard pid != 0 else { return nil }
            return Int(exactly: pid)
        }

        /// Active GPU (Metal textures/buffers/non-volatile IOSurfaces) and
        /// resident terminal page-buffer memory owned by this surface.
        @MainActor
        var memoryStats: (gpuBytes: UInt64, terminalBytes: UInt64) {
            let stats = ghostty_surface_memory_stats(surface)
            return (gpuBytes: stats.gpu_bytes, terminalBytes: stats.terminal_bytes)
        }

        /// The executable currently owning the PTY foreground process group.
        /// This stays available while an interactive CLI is waiting at its own
        /// prompt, when no hook event may be active yet.
        ///
        /// When Ghostty launches a non-shell command directly via `/usr/bin/login`,
        /// the child binary inherits `login`'s process group rather than calling
        /// `setpgid`/`tcsetpgrp`, so `tcgetpgrp` points at `/usr/bin/login`.
        /// Unwrap that wrapper to the child executable running inside the group.
        @MainActor
        var foregroundExecutablePath: String? {
            guard let pid = foregroundPID else { return nil }
            return Self.resolveForegroundExecutablePath(forPGID: pid_t(pid))
        }

        static func resolveForegroundExecutablePath(forPGID pgid: pid_t) -> String? {
            guard pgid > 0 else { return nil }
            let leaderPath = Self.executablePath(forPID: pgid)
            guard Self.isLoginWrapperPath(leaderPath) else {
                return leaderPath
            }
            let capacityHint = proc_listpgrppids(pgid, nil, 0)
            guard capacityHint > 0 else { return leaderPath }
            var pids = [pid_t](repeating: 0, count: Int(capacityHint) + 8)
            let bufferSize = Int32(pids.count * MemoryLayout<pid_t>.stride)
            let count = proc_listpgrppids(pgid, &pids, bufferSize)
            guard count > 0 else { return leaderPath }

            let members: [(pid: pid_t, ppid: pid_t?, executablePath: String?)] = Set(
                pids.prefix(Int(count))
            )
            .filter { $0 > 0 && $0 != pgid }
            .sorted()
            .map { memberPID in
                (
                    pid: memberPID,
                    ppid: Self.bsdInfo(forPID: memberPID).map { pid_t($0.pbi_ppid) },
                    executablePath: Self.executablePath(forPID: memberPID)
                )
            }
            return Self.resolveForegroundExecutablePath(
                leaderPID: pgid,
                leaderExecutablePath: leaderPath,
                groupMembers: members
            )
        }

        static func resolveForegroundExecutablePath(
            leaderPID: pid_t,
            leaderExecutablePath: String?,
            groupMembers: [(pid: pid_t, ppid: pid_t?, executablePath: String?)]
        ) -> String? {
            guard Self.isLoginWrapperPath(leaderExecutablePath) else {
                return leaderExecutablePath
            }
            let nonLoginMembers = groupMembers
                .filter { member in
                    guard member.pid != leaderPID,
                          let path = member.executablePath,
                          !path.isEmpty else {
                        return false
                    }
                    return !Self.isLoginWrapperPath(path)
                }
                .sorted { $0.pid < $1.pid }

            if let directChild = nonLoginMembers.first(where: { $0.ppid == leaderPID }) {
                return directChild.executablePath
            }
            if let earliestMember = nonLoginMembers.first {
                return earliestMember.executablePath
            }
            return leaderExecutablePath
        }

        private static func isLoginWrapperPath(_ executablePath: String?) -> Bool {
            guard let executablePath, !executablePath.isEmpty else { return false }
            return (executablePath as NSString).lastPathComponent.lowercased() == "login"
        }

        /// Reconstructs the active SSH invocation for a new terminal surface.
        /// The executable path and terminal environment come from the kernel
        /// rather than terminal text, and every argv element is quoted
        /// independently before shell input.
        ///
        /// Cloned sessions always go through Adeck/Ghostty's `+ssh` wrapper
        /// (mirroring the `ssh()` shell integration function) so `TERM`
        /// compatibility and terminfo handling stay intact even when the source
        /// session ran `/usr/bin/ssh` directly or the new shell shadows `ssh`.
        static func sshCloneCommand(
            from identities: [ProcessIdentity],
            remoteDirectory: String? = nil,
            inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
            shellIntegrationFeatures: Ghostty.Config.ShellIntegrationFeatures = .defaultValue,
            wrapperExecutablePath: String? = Ghostty.Surface.defaultSSHWrapperExecutablePath()
        ) -> String? {
            // Prefer the Ghostty/Adeck `+ssh` wrapper over its child `ssh` process.
            // On macOS, SIP strips `envp` from `/usr/bin/ssh` in `KERN_PROCARGS2`,
            // so cloning the child binary directly loses `TERM` (`xterm-256color` vs
            // `xterm-ghostty`) and leaks internal `-o SendEnv=...` flags.
            if let wrapper = identities.compactMap({ identity -> (ProcessIdentity, SSHCloneCommandBuilder.ParsedWrapperInvocation)? in
                guard Self.isGhosttySSHWrapper(identity),
                      let parsed = SSHCloneCommandBuilder.parseWrapperInvocation(arguments: identity.arguments)
                else { return nil }
                return (identity, parsed)
            }).max(by: { $0.0.pid < $1.0.pid }) {
                let (identity, parsed) = wrapper
                guard let executablePath = identity.executablePath ?? wrapperExecutablePath else {
                    return nil
                }
                let sshArgs = SSHCloneCommandBuilder.applyRemoteDirectory(
                    remoteDirectory,
                    to: parsed.sshArguments) ?? parsed.sshArguments
                let tokens = [executablePath, "+ssh"] + parsed.wrapperFlags + ["--"] + sshArgs
                guard tokens.allSatisfy({ !Ghostty.Shell.containsControlCharacters($0) }) else {
                    return nil
                }
                return tokens.map(Ghostty.Shell.quote).joined(separator: " ")
            }

            if identities.contains(where: Self.isNonInteractiveSSHTransportCaller) {
                return nil
            }

            let directSSH = identities.filter {
                $0.executablePath?.split(separator: "/").last == "ssh"
                    && !$0.arguments.isEmpty
                    && $0.executablePath != nil
            }
            // Prefer interactive SSH sessions over ProxyJump (`-W`) or probe (`-G`) helpers.
            let interactiveSSH = directSSH.filter {
                SSHConnectionIdentity.parse(arguments: $0.arguments) != nil
            }
            if let identity = interactiveSSH.max(by: { $0.pid < $1.pid }),
               let executablePath = identity.executablePath {
                let rawArgs = Array(identity.arguments.dropFirst())
                let resolvedFeatures = SSHCloneCommandBuilder.shellIntegrationSSHFlags(
                    from: identity.terminalEnvironment
                ) ?? (
                    sshEnv: shellIntegrationFeatures.contains(.sshEnv),
                    sshTerminfo: shellIntegrationFeatures.contains(.sshTerminfo)
                )

                if let wrapperExecutablePath,
                   resolvedFeatures.sshEnv || resolvedFeatures.sshTerminfo {
                    let cleanedArgs = SSHCloneCommandBuilder.strippingGhosttyForwardedEnvOptions(from: rawArgs)
                    let sshArgs = SSHCloneCommandBuilder.applyRemoteDirectory(
                        remoteDirectory,
                        to: cleanedArgs) ?? cleanedArgs
                    var wrapperFlags = SSHCloneCommandBuilder.wrapperFlags(
                        sshEnv: resolvedFeatures.sshEnv,
                        sshTerminfo: resolvedFeatures.sshTerminfo)
                    if executablePath != "/usr/bin/ssh" {
                        wrapperFlags.append("--ssh=\(executablePath)")
                    }
                    let tokens = [wrapperExecutablePath, "+ssh"] + wrapperFlags + ["--"] + sshArgs
                    guard tokens.allSatisfy({ !Ghostty.Shell.containsControlCharacters($0) }) else {
                        return nil
                    }
                    return tokens.map(Ghostty.Shell.quote).joined(separator: " ")
                }

                let sshArgs = SSHCloneCommandBuilder.applyRemoteDirectory(
                    remoteDirectory,
                    to: rawArgs) ?? rawArgs
                let envPrefix = SSHCloneCommandBuilder.environmentPrefixTokens(
                    from: identity.terminalEnvironment,
                    inheritedEnvironment: inheritedEnvironment)
                let tokens = envPrefix + [executablePath] + sshArgs
                guard tokens.allSatisfy({ !Ghostty.Shell.containsControlCharacters($0) }) else {
                    return nil
                }
                return tokens.map(Ghostty.Shell.quote).joined(separator: " ")
            }

            return nil
        }

        /// Returns a clone command when the foreground process group owns SSH.
        static func sshCloneCommand(
            processGroupID: Int,
            remoteDirectory: String? = nil,
            shellIntegrationFeatures: Ghostty.Config.ShellIntegrationFeatures = .defaultValue,
            wrapperExecutablePath: String? = Ghostty.Surface.defaultSSHWrapperExecutablePath()
        ) -> String? {
            guard processGroupID > 0 else { return nil }
            let identities = processIdentitiesByGroup([processGroupID])[processGroupID] ?? []
            return sshCloneCommand(
                from: identities,
                remoteDirectory: remoteDirectory,
                shellIntegrationFeatures: shellIntegrationFeatures,
                wrapperExecutablePath: wrapperExecutablePath)
        }

        private static func defaultSSHWrapperExecutablePath() -> String? {
            guard let path = Bundle.main.executablePath else { return nil }
            let name = (path as NSString).lastPathComponent.lowercased()
            guard name == "adeck" || name == "ghostty" else { return nil }
            return path
        }

        static func sshConnectionState(from identities: [ProcessIdentity]) -> SSHConnectionState {
            let directSSH = identities.filter { $0.executablePath?.split(separator: "/").last == "ssh" }
            let wrapperSSH = identities.filter(Self.isGhosttySSHWrapper)
            if wrapperSSH.isEmpty && identities.contains(where: Self.isNonInteractiveSSHTransportCaller) {
                return .local
            }
            if directSSH.isEmpty && wrapperSSH.isEmpty {
                return !identities.isEmpty && identities.allSatisfy { $0.executablePath != nil } ? .local : .unknown
            }
            // The outer SSH client precedes ProxyJump helpers; forwarding-only helpers are excluded.
            for identity in directSSH.sorted(by: { $0.pid < $1.pid }) {
                if let endpoint = SSHConnectionIdentity.parse(arguments: identity.arguments) {
                    return .remote(endpoint)
                }
            }
            // Recognize `adeck +ssh` / `ghostty +ssh` before it spawns `/usr/bin/ssh` or while `ssh -G` probes.
            for identity in wrapperSSH.sorted(by: { $0.pid < $1.pid }) {
                if let endpoint = SSHConnectionIdentity.parseWrapper(arguments: identity.arguments) {
                    return .remote(endpoint)
                }
            }
            if wrapperSSH.isEmpty && !directSSH.isEmpty
                && directSSH.allSatisfy({ SSHConnectionIdentity.isNonInteractiveTransportInvocation(arguments: $0.arguments) }) {
                return .local
            }
            return .unknown
        }

        private static func isNonInteractiveSSHTransportCaller(_ identity: ProcessIdentity) -> Bool {
            guard let name = identity.executablePath?.split(separator: "/").last?.lowercased() else {
                return false
            }
            if name == "git" || name.hasPrefix("git-") {
                return true
            }
            return ["scp", "sftp", "rsync", "hg", "svn", "rclone", "borg"].contains(name)
        }

        private static func isGhosttySSHWrapper(_ identity: ProcessIdentity) -> Bool {
            guard let name = identity.executablePath?.split(separator: "/").last?.lowercased(),
                  name == "adeck" || name == "ghostty",
                  identity.arguments.count > 1,
                  identity.arguments[1] == "+ssh" else { return false }
            return true
        }

        static func sshConnectionState(processGroupID: Int) -> SSHConnectionState {
            let identities = processIdentitiesByGroup([processGroupID])[processGroupID] ?? []
            return sshConnectionState(from: identities)
        }

        /// Inspect a single live PID's executable path, arguments, and tracked
        /// terminal environment via `proc_pidpath` + `KERN_PROCARGS2`.
        static func processIdentity(forPID pid: Int) -> ProcessIdentity? {
            guard pid > 0 else { return nil }
            let rawPID = pid_t(pid)
            let exePath = Self.executablePath(forPID: rawPID)
            let processArgs = Self.processArgumentsAndTerminalEnv(forPID: rawPID)
            guard exePath != nil || !processArgs.arguments.isEmpty else { return nil }
            return ProcessIdentity(
                pid: pid,
                executablePath: exePath,
                arguments: processArgs.arguments,
                terminalEnvironment: processArgs.terminalEnvironment)
        }

        /// Members of each requested foreground process group. macOS can report
        /// the group leader (often `/usr/bin/login`) as the foreground PID while
        /// the actual agent CLI is another process in that same group. All groups
        /// are collected in one system-process scan per Channel refresh.
        static func processIdentitiesByGroup(
            _ groupIDs: Set<Int>
        ) -> [Int: [ProcessIdentity]] {
            guard !groupIDs.isEmpty else { return [:] }
            var result = Dictionary(uniqueKeysWithValues: groupIDs.map { ($0, [ProcessIdentity]()) })
            for groupID in groupIDs {
                let capacityHint = proc_listpgrppids(pid_t(groupID), nil, 0)
                guard capacityHint > 0 else { continue }
                var pids = [pid_t](
                    repeating: 0,
                    count: Int(capacityHint) + 8)
                let bufferSize = Int32(pids.count * MemoryLayout<pid_t>.size)
                let count = proc_listpgrppids(pid_t(groupID), &pids, bufferSize)
                guard count > 0 else { continue }
                result[groupID] = Set(pids.prefix(Int(count))).filter { $0 > 0 }.map { pid in
                    let processArgs = Self.processArgumentsAndTerminalEnv(forPID: pid)
                    return ProcessIdentity(
                        pid: Int(pid),
                        executablePath: Self.executablePath(forPID: pid),
                        arguments: processArgs.arguments,
                        terminalEnvironment: processArgs.terminalEnvironment)
                }
                result[groupID]?.sort { $0.pid < $1.pid }
            }
            return result
        }

        private static let trackedTerminalEnvKeys: Set<String> = [
            "TERM", "COLORTERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION",
            "LANG", "LC_ALL", "LC_CTYPE", "GHOSTTY_SHELL_FEATURES"
        ]

        private static func executablePath(forPID pid: pid_t) -> String? {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let length = proc_pidpath(pid, &path, UInt32(path.count))
            guard length > 0 else { return nil }
            return String(cString: path)
        }

        private static func processArgumentsAndTerminalEnv(
            forPID pid: pid_t
        ) -> (arguments: [String], terminalEnvironment: [String: String]) {
            var mib = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return ([], [:]) }
            var buffer = [UInt8](repeating: 0, count: size)
            guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0,
                  size > MemoryLayout<Int32>.size else { return ([], [:]) }
            let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
            guard argc > 0, argc < 256 else { return ([], [:]) }

            var offset = MemoryLayout<Int32>.size
            while offset < size && buffer[offset] != 0 { offset += 1 }
            while offset < size && buffer[offset] == 0 { offset += 1 }

            var arguments: [String] = []
            for _ in 0..<argc where offset < size {
                let start = offset
                while offset < size && buffer[offset] != 0 { offset += 1 }
                if let value = String(bytes: buffer[start..<offset], encoding: .utf8) {
                    arguments.append(value)
                }
                if offset < size { offset += 1 }
            }

            while offset < size && buffer[offset] == 0 { offset += 1 }

            var terminalEnvironment: [String: String] = [:]
            while offset < size && buffer[offset] != 0 {
                let start = offset
                while offset < size && buffer[offset] != 0 { offset += 1 }
                if offset > start,
                   let entry = String(bytes: buffer[start..<offset], encoding: .utf8),
                   let equals = entry.firstIndex(of: "=") {
                    let key = String(entry[..<equals])
                    if trackedTerminalEnvKeys.contains(key) {
                        terminalEnvironment[key] = String(entry[entry.index(after: equals)...])
                    }
                }
                if offset < size { offset += 1 }
            }

            return (arguments, terminalEnvironment)
        }

        /// The PTY device name for this surface.
        @MainActor
        var ttyName: String? {
            let ttyName = AllocatedString(ghostty_surface_tty_name(surface)).string
            return ttyName.isEmpty ? nil : ttyName
        }

        /// Lightweight process metadata used to locate the terminal surface's
        /// own root interactive shell process on its controlling PTY.
        struct TTYProcessSnapshot: Sendable, Equatable {
            let pid: pid_t
            let ppid: pid_t
            let ttyDev: UInt32
            let executablePath: String?
            let arguments: [String]
        }

        /// The PID of the terminal surface's own root interactive shell,
        /// resolved by walking up `ppid` from the PTY foreground process group
        /// while remaining on the same controlling TTY.
        @MainActor
        var terminalShellPID: Int? {
            guard let fg = foregroundPID, fg > 0 else { return nil }
            let ttyDev = Self.deviceID(forTTYPath: ttyName)
            guard let pid = Self.resolveTerminalShellPID(
                foregroundPGID: pid_t(fg),
                ttyDev: ttyDev
            ) else { return nil }
            return Int(pid)
        }

        /// The kernel working directory of the terminal surface's own root
        /// interactive shell process (`PROC_PIDVNODEPATHINFO`).
        ///
        /// Unlike `foregroundCwd` (which tracks child scripts like
        /// `bash deploy.sh` or subshells) and OSC 7 `pwd` (which can be
        /// temporarily overwritten by scripts/subshells), the root shell's own
        /// kernel cwd only changes when the terminal itself changes directory.
        @MainActor
        var terminalShellCwd: String? {
            guard let pid = terminalShellPID else { return nil }
            return Self.cwd(forPID: pid_t(pid))
        }

        /// The working directory of the foreground process attached to the PTY,
        /// read directly from the kernel via `proc_pidinfo`.
        ///
        /// Unlike ``OSSurfaceView/pwd`` — which is only updated when the shell
        /// emits an OSC 7 report — this works even when a long-running program
        /// (e.g. an AI-agent CLI) owns the PTY and the shell never prints another
        /// prompt, so it serves as a fallback for cwd-scoped UI that would
        /// otherwise be empty until the next OSC 7 arrives.
        @MainActor
        var foregroundCwd: String? {
            guard let pid = foregroundPID else { return nil }
            return Self.cwd(forPID: pid_t(pid))
        }

        private static func deviceID(forTTYPath ttyPath: String?) -> UInt32? {
            guard let ttyPath, !ttyPath.isEmpty else { return nil }
            var st = stat()
            guard stat(ttyPath, &st) == 0 else { return nil }
            return UInt32(bitPattern: Int32(st.st_rdev))
        }

        private static func bsdInfo(forPID pid: pid_t) -> proc_bsdinfo? {
            guard pid > 0 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            return info
        }

        static func resolveTerminalShellPID(
            foregroundPGID: pid_t,
            ttyDev: UInt32?,
            appPID: pid_t = getpid()
        ) -> pid_t? {
            guard foregroundPGID > 0 else { return nil }

            let seedPID: pid_t? = {
                if bsdInfo(forPID: foregroundPGID) != nil {
                    return foregroundPGID
                }
                let capacityHint = proc_listpgrppids(foregroundPGID, nil, 0)
                guard capacityHint > 0 else { return nil }
                var pids = [pid_t](
                    repeating: 0,
                    count: Int(capacityHint) / MemoryLayout<pid_t>.stride + 8
                )
                let bufferSize = Int32(pids.count * MemoryLayout<pid_t>.stride)
                let count = proc_listpgrppids(foregroundPGID, &pids, bufferSize)
                guard count > 0 else { return nil }
                return pids.prefix(Int(count)).first { $0 > 0 && bsdInfo(forPID: $0) != nil }
            }()

            guard let seedPID else { return nil }
            return resolveTerminalShellPID(
                startingFrom: seedPID,
                ttyDev: ttyDev,
                appPID: appPID,
                lookup: { pid in
                    guard let info = Self.bsdInfo(forPID: pid) else { return nil }
                    let exe = Self.executablePath(forPID: pid)
                    return TTYProcessSnapshot(
                        pid: pid,
                        ppid: pid_t(info.pbi_ppid),
                        ttyDev: info.e_tdev,
                        executablePath: exe,
                        arguments: []
                    )
                },
                argumentsForPID: { pid in
                    Self.processArgumentsAndTerminalEnv(forPID: pid).arguments
                }
            )
        }

        static func resolveTerminalShellPID(
            startingFrom seedPID: pid_t,
            ttyDev: UInt32?,
            appPID: pid_t = getpid(),
            lookup: (pid_t) -> TTYProcessSnapshot?,
            argumentsForPID: ((pid_t) -> [String])? = nil
        ) -> pid_t? {
            guard seedPID > 1, let seed = lookup(seedPID) else { return nil }
            let expectedTTYDev: UInt32? = ttyDev ?? (seed.ttyDev != 0 ? seed.ttyDev : nil)

            var rootCandidate: TTYProcessSnapshot?
            var cursor = seedPID
            var visited = Set<pid_t>()
            for _ in 0..<64 {
                guard cursor > 1, cursor != appPID, visited.insert(cursor).inserted else { break }
                guard let snapshot = (cursor == seedPID ? seed : lookup(cursor)) else { break }
                if let expectedTTYDev, snapshot.ttyDev != expectedTTYDev {
                    break
                }
                if let exe = snapshot.executablePath,
                   (exe as NSString).lastPathComponent.lowercased() == "login" {
                    break
                }
                rootCandidate = snapshot
                guard snapshot.ppid > 1, snapshot.ppid != cursor else { break }
                cursor = snapshot.ppid
            }

            guard let rootCandidate else { return nil }
            let args = argumentsForPID?(rootCandidate.pid) ?? rootCandidate.arguments
            guard SidebarDirectoryResolver.isInteractiveShellInvocation(
                executable: rootCandidate.executablePath,
                arguments: args
            ) else {
                return nil
            }
            return rootCandidate.pid
        }

        /// The current working directory of a process, via
        /// `proc_pidinfo(PROC_PIDVNODEPATHINFO)`. Returns nil if it can't be read
        /// (e.g. the process exited or belongs to another user).
        @MainActor
        private static func cwd(forPID pid: pid_t) -> String? {
            guard pid > 0 else { return nil }
            var info = proc_vnodepathinfo()
            let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
            let path = withUnsafePointer(to: info.pvi_cdir.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            return path.isEmpty ? nil : path
        }

        /// A recorded shell command for the history sidebar.
        struct CommandBlock: Identifiable {
            /// Opaque newest-first locator passed back to `jumpToBlock`.
            let index: UInt64
            /// The command line text (may include the shell prompt prefix).
            let command: String
            /// Whether the prompt pin is still in scrollback (jumpable).
            let hasInputMarker: Bool
            /// Terminal working directory after the command, if known.
            let cwdAfter: String?
            /// Unix timestamp when the command was recorded.
            let timestamp: Date?
            /// Whether this command changed the terminal working directory.
            let directoryChanged: Bool

            var id: UInt64 { index }
        }

        /// Enumerate the surface's recorded commands, newest first.
        @MainActor
        func commandBlocks() -> [CommandBlock] {
            var list = ghostty_command_blocks_s()
            guard ghostty_surface_command_blocks(surface, &list) else { return [] }
            defer { ghostty_surface_free_command_blocks(&list) }
            guard let ptr = list.blocks, list.len > 0 else { return [] }

            var result: [CommandBlock] = []
            result.reserveCapacity(Int(list.len))
            for b in UnsafeBufferPointer(start: ptr, count: Int(list.len)) {
                let command: String
                if let c = b.command, b.command_len > 0 {
                    command = String(
                        bytes: UnsafeRawBufferPointer(start: c, count: Int(b.command_len)),
                        encoding: .utf8) ?? ""
                } else {
                    command = ""
                }
                let cwdAfter: String?
                if let c = b.cwd_after, b.cwd_after_len > 0 {
                    cwdAfter = String(
                        bytes: UnsafeRawBufferPointer(start: c, count: Int(b.cwd_after_len)),
                        encoding: .utf8)
                } else {
                    cwdAfter = nil
                }
                let timestamp = b.timestamp_secs > 0
                    ? Date(timeIntervalSince1970: TimeInterval(b.timestamp_secs))
                    : nil
                result.append(.init(
                    index: b.index,
                    command: command,
                    hasInputMarker: b.has_input_marker,
                    cwdAfter: cwdAfter,
                    timestamp: timestamp,
                    directoryChanged: b.directory_changed))
            }
            return result
        }

        /// Scroll to and highlight the command block with the given locator.
        @MainActor
        func jumpToBlock(_ index: UInt64) {
            ghostty_surface_jump_to_block(surface, index)
        }

        /// Send a mouse button event to the terminal.
        ///
        /// This sends a complete mouse button event including the button state (press/release),
        /// which button was pressed, and any modifier keys that were held during the event.
        /// The terminal processes this event according to its mouse handling configuration.
        ///
        /// - Parameter event: The mouse button event to send to the terminal
        @MainActor
        func sendMouseButton(_ event: Input.MouseButtonEvent) {
            ghostty_surface_mouse_button(
                surface,
                event.action.cMouseState,
                event.button.cMouseButton,
                event.mods.cMods)
        }

        /// Send a mouse position event to the terminal.
        ///
        /// This reports the current mouse position to the terminal, which may be used
        /// for mouse tracking, hover effects, or other position-dependent features.
        /// The terminal will only receive these events if mouse reporting is enabled.
        ///
        /// - Parameter event: The mouse position event to send to the terminal
        @MainActor
        func sendMousePos(_ event: Input.MousePosEvent) {
            ghostty_surface_mouse_pos(
                surface,
                event.x,
                event.y,
                event.mods.cMods)
        }

        /// Send a mouse scroll event to the terminal.
        ///
        /// This sends scroll wheel input to the terminal with delta values for both
        /// horizontal and vertical scrolling, along with precision and momentum information.
        /// The terminal processes this according to its scroll handling configuration.
        ///
        /// - Parameter event: The mouse scroll event to send to the terminal
        @MainActor
        func sendMouseScroll(_ event: Input.MouseScrollEvent) {
            ghostty_surface_mouse_scroll(
                surface,
                event.x,
                event.y,
                event.mods.cScrollMods)
        }

        /// Perform a keybinding action.
        ///
        /// The action can be any valid keybind parameter. e.g. `keybind = goto_tab:4`
        /// you can perform `goto_tab:4` with this.
        ///
        /// Returns true if the action was performed. Invalid actions return false.
        @MainActor
        func perform(action: String) -> Bool {
            let len = action.utf8CString.count
            if len == 0 { return false }
            return action.withCString { cString in
                ghostty_surface_binding_action(surface, cString, UInt(len - 1))
            }
        }
    }
}
