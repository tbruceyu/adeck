import AppKit
import Cocoa
import GhosttyKit
import AdeckHUD
import AdeckCore
import ObjectiveC

private let appLanguage = AdeckAppLanguage.loadAndMigrate()
UserDefaults.standard.set([appLanguage.rawValue], forKey: "AppleLanguages")
setenv("ADECK_LANGUAGE", appLanguage.rawValue, 1)

private final class AdeckLocalizedBundle: Bundle {
    nonisolated(unsafe) static var language = AdeckAppLanguage.english
    nonisolated(unsafe) static var simplifiedChineseBundle: Bundle?

    override func localizedString(
        forKey key: String,
        value: String?,
        table tableName: String?
    ) -> String {
        guard Self.language == .simplifiedChinese,
              let bundle = Self.simplifiedChineseBundle else {
            return value ?? key
        }
        return bundle.localizedString(forKey: key, value: value, table: tableName)
    }
}

AdeckLocalizedBundle.language = appLanguage
if let path = Bundle.main.path(forResource: "zh-Hans", ofType: "lproj") {
    AdeckLocalizedBundle.simplifiedChineseBundle = Bundle(path: path)
}
object_setClass(Bundle.main, AdeckLocalizedBundle.self)

// Initialize Ghostty global state. We do this once right away because the
// CLI APIs require it and it lets us ensure it is done immediately for the
// rest of the app.
if ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) != GHOSTTY_SUCCESS {
    Ghostty.logger.critical("ghostty_init failed")

    // We also write to stderr if this is executed from the CLI or zig run
    switch Ghostty.launchSource {
    case .cli, .zig_run:
        let stderrHandle = FileHandle.standardError
        stderrHandle.write(
            "Adeck failed to initialize! If you're executing Adeck from the command line\n" +
            "then this is usually because an invalid action or multiple actions were specified.\n" +
            "Actions start with the `+` character.\n\n" +
            "View all available actions by running `adeck +help`.\n")
        exit(1)

    case .app:
        // For the app we exit immediately. We should handle this case more
        // gracefully in the future.
        exit(1)
    }
}

// This will run the CLI action and exit if one was specified. A CLI
// action is a command starting with a `+`, such as `adeck +boo`.
ghostty_cli_try_action()

// Pin the GUI app's own bundle-isolated Agent Control socket paths before
// Ghostty starts its IPC server, so a Debug app launched from a Release
// Adeck terminal never inherits or unlinks Release's control sockets.
// Re-sync Ghostty's cached `environ` snapshot immediately because `setenv`
// may reallocate and free libc's `environ` array, leaving `ghostty_init`'s
// cached slice dangling.
setenv("ADECK_CTL_SOCKET_PATH", SocketPath.ctlHostPath(), 1)
setenv("ADECK_AGENT_SOCKET_PATH", SocketPath.agentHostPath(), 1)
ghostty_sync_environ()

_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
