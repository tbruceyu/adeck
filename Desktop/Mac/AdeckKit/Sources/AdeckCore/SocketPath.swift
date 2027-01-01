import Foundation
import Darwin

public enum SocketPath {
    public static func isDebugBundleIdentifier(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .hasSuffix(".debug")
    }

    public static func isDebugSocketPath(_ socketPath: String) -> Bool {
        socketPath.trimmingCharacters(in: .whitespacesAndNewlines)
            .hasSuffix("-debug.sock")
    }

    /// Canonical installed path for this app's `adeck-bridge` binary.
    /// Release owns `~/.adeck/adeck-bridge`; Debug owns
    /// `~/.adeck/adeck-bridge-debug` so concurrent Debug and Release
    /// instances never overwrite each other's helper executable, and neither
    /// collides with upstream AdeckHUD (`~/.adeck/adeck-bridge`).
    public static func bridgeBinaryPath(
        homeDirectory: String = NSHomeDirectory(),
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> String {
        let filename = isDebugBundleIdentifier(bundleIdentifier)
            ? "adeck-bridge-debug"
            : "adeck-bridge"
        return "\(homeDirectory)/.adeck/\(filename)"
    }

    /// Returns the Debug bridge path when a hook invoked the shared Release
    /// bridge entry point from a Debug Adeck pane (`ADECK_HOOK_SOCKET_PATH`
    /// ending in `-debug.sock`), allowing `execv` handoff without clobbering
    /// Release's binary.
    public static func delegatedBridgePath(
        socketPath: String,
        currentExecutablePath: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        isExecutable: (String) -> Bool = { path in
            var info = stat()
            guard stat(path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_uid == getuid() else {
                return false
            }
            return access(path, X_OK) == 0
        }
    ) -> String? {
        guard environment["ADECK_BRIDGE_REEXEC"] != "1",
              isDebugSocketPath(socketPath) else {
            return nil
        }
        let debugBridge = bridgeBinaryPath(
            homeDirectory: homeDirectory,
            bundleIdentifier: "dev.adeck.mac.debug"
        )
        let resolvedCurrent = URL(fileURLWithPath: currentExecutablePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        let resolvedDebug = URL(fileURLWithPath: debugBridge)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        guard resolvedCurrent != resolvedDebug, isExecutable(resolvedDebug) else {
            return nil
        }
        return resolvedDebug
    }

    public static func resolveHost(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        uid: uid_t = getuid()
    ) -> String {
        let suffix = isDebugBundleIdentifier(bundleIdentifier) ? "-debug" : ""
        return "/tmp/adeck-hook-\(uid)\(suffix).sock"
    }

    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        uid: uid_t = getuid()
    ) -> String {
        if let env = environment["ADECK_HOOK_SOCKET_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return resolveHost(bundleIdentifier: bundleIdentifier, uid: uid)
    }

    public static func remoteSocketPath(
        uid: String,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> String {
        let suffix = isDebugBundleIdentifier(bundleIdentifier) ? "-debug" : ""
        return "/tmp/adeck-hook-\(uid)\(suffix).sock"
    }

    /// Client socket path (honors `ADECK_HOOK_SOCKET_PATH` exported by the hosting Adeck pane).
    public static var path: String {
        resolve()
    }

    /// Host app listener socket path (strictly isolated by bundle identifier and UID so a
    /// Debug app launched from a Release Adeck shell cannot inherit and unlink Release's socket).
    public static var hostPath: String {
        resolveHost()
    }

    /// Host app listener socket path for the Zig Agent Control CLI (`adeck +ctl`).
    public static func ctlHostPath(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        uid: uid_t = getuid(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        controlSocketPath(
            suffix: "ctl.sock",
            bundleIdentifier: bundleIdentifier,
            uid: uid,
            environment: environment
        )
    }

    /// Host app listener socket path for Swift Agent/AdeckDaemon control (`adeck +ctl agent|daemon`).
    public static func agentHostPath(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        uid: uid_t = getuid(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        controlSocketPath(
            suffix: "agent.sock",
            bundleIdentifier: bundleIdentifier,
            uid: uid,
            environment: environment
        )
    }

    // MARK: - AdeckDaemon Engine Paths (Unified Under ~/.adeck/daemon)

    /// Canonical root directory for AdeckDaemon state, logs, workspace, and sockets.
    /// Release uses `~/.adeck/daemon`; Debug isolates into `~/.adeck/daemon-debug`.
    public static func adeckDaemonDataDirectoryPath(
        homeDirectory: String = NSHomeDirectory(),
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let env = environment["ADECK_DAEMON_DATA_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return (env as NSString).expandingTildeInPath
        }
        let dirName = isDebugBundleIdentifier(bundleIdentifier) ? "daemon-debug" : "daemon"
        return "\(homeDirectory)/.adeck/\(dirName)"
    }

    /// Canonical Unix domain socket path for local AdeckDaemon control API & SSE streaming.
    public static func adeckDaemonControlSocketPath(
        homeDirectory: String = NSHomeDirectory(),
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let env = environment["ADECK_DAEMON_CONTROL_SOCKET"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return (env as NSString).expandingTildeInPath
        }
        let dataDir = adeckDaemonDataDirectoryPath(
            homeDirectory: homeDirectory,
            bundleIdentifier: bundleIdentifier,
            environment: environment
        )
        return "\(dataDir)/control.sock"
    }

    /// Short Unix domain socket path for AdeckDaemon local/SSH-forwarded CLI hooks.
    public static func adeckDaemonHookSocketPath(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        uid: uid_t = getuid(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let env = environment["ADECK_DAEMON_HOOK_SOCKET_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return (env as NSString).expandingTildeInPath
        }
        let suffix = isDebugBundleIdentifier(bundleIdentifier) ? "-debug" : ""
        return "/tmp/adeck-daemon-hook-\(uid)\(suffix).sock"
    }

    /// Default working directory for AdeckDaemon sessions under `~/.adeck/daemon/workspace`.
    public static func adeckDaemonBotRootPath(
        homeDirectory: String = NSHomeDirectory(),
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let dataDir = adeckDaemonDataDirectoryPath(
            homeDirectory: homeDirectory,
            bundleIdentifier: bundleIdentifier,
            environment: environment
        )
        return "\(dataDir)/bot"
    }

    /// Unified daemon log file shared by Adeck Mac and the `adeck-daemon` CLI.
    public static func adeckDaemonLogFilePath(
        homeDirectory: String = NSHomeDirectory(),
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let dataDir = adeckDaemonDataDirectoryPath(
            homeDirectory: homeDirectory,
            bundleIdentifier: bundleIdentifier,
            environment: environment
        )
        return "\(dataDir)/logs/daemon.log"
    }

    /// Discovery file (`0600`) recording the active loopback TCP/IP endpoint
    /// (`127.0.0.1:<port>`) and per-instance Bearer token for this daemon instance.
    /// Automatically isolated per Release, Debug, and `ADECK_DAEMON_DATA_DIR` test runs.
    public static func adeckDaemonHTTPEndpointFilePath(
        homeDirectory: String = NSHomeDirectory(),
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let dataDir = adeckDaemonDataDirectoryPath(
            homeDirectory: homeDirectory,
            bundleIdentifier: bundleIdentifier,
            environment: environment
        )
        return "\(dataDir)/http.endpoint"
    }

    /// Preferred loopback TCP bind address passed to `adeck-daemon serve`.
    /// Defaults to `"127.0.0.1:0"` so the OS allocates a conflict-free loopback port
    /// per Release, Debug, or isolated test instance unless `ADECK_DAEMON_HTTP_BIND` is set.
    public static func adeckDaemonHTTPBindAddress(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let env = environment["ADECK_DAEMON_HTTP_BIND"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return "127.0.0.1:0"
    }

    private static func controlSocketPath(
        suffix: String,
        bundleIdentifier: String?,
        uid: uid_t,
        environment: [String: String]
    ) -> String {
        let rawTmp = (environment["TMPDIR"] ?? "/tmp")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let base = rawTmp.isEmpty ? "/tmp" : "/\(rawTmp)"
        let debugTag = isDebugBundleIdentifier(bundleIdentifier) ? "-debug" : ""
        return "\(base)/adeck-\(uid)\(debugTag).\(suffix)"
    }
}
