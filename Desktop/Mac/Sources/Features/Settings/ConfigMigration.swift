import AppKit
import GhosttyKit

/// One-time, startup migration of the configuration file to Adeck's own
/// `config.adeck`.
///
/// Adeck's config lives in its app-support directory as `config.adeck`. If
/// that file doesn't exist yet but a legacy `config.ghostty` (from before the
/// rename / rebrand) does and is non-empty, we offer to import it. In every
/// other case we do nothing and let the core create a fresh `config.adeck`.
///
/// This must run *before* the Ghostty core loads its configuration (i.e. before
/// `Ghostty.App` is constructed), so it is invoked at the very top of the
/// `AppDelegate` initializer.
enum ConfigMigration {
    /// Adeck's app-support directory (matches the Zig core's runtime bundle ID).
    private static var appSupportDir: URL {
        let bundleID = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(bundleID, isDirectory: true)
    }

    /// The canonical config file Adeck reads and writes.
    private static var newConfigURL: URL {
        appSupportDir.appendingPathComponent("config.adeck")
    }

    /// Locations where a legacy `config.ghostty` may live, most-preferred first.
    private static var legacyConfigURLs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent(
                "Library/Application Support/com.mitchellh.ghostty/config.ghostty"),
            home.appendingPathComponent(".config/ghostty/config.ghostty"),
        ]
    }

    /// Run the migration if needed. Safe to call once at launch.
    static func runIfNeeded() {
        #if DEBUG
        // Keep Debug builds completely isolated from shared legacy configs and
        // avoid prompting developers on fresh Debug app-support directories.
        return
        #else
        let fm = FileManager.default

        // Already have our own config: nothing to do.
        if fm.fileExists(atPath: newConfigURL.path) { return }

        // Look for a non-empty legacy config.ghostty to offer importing.
        guard let legacy = legacyConfigURLs.first(where: { isNonEmptyFile($0) }) else {
            // No legacy file: the core will create a fresh config.adeck.
            return
        }

        guard promptToImport(from: legacy) else {
            // User declined: the core will create a fresh config.adeck.
            return
        }

        do {
            try fm.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
            // Import only the keys we still support; drop anything unsupported.
            let imported = filteredConfig(from: legacy)
            try imported.write(to: newConfigURL, atomically: true, encoding: .utf8)
        } catch {
            // Best-effort: if the import fails, the core still creates a fresh
            // config.adeck, so we don't surface this beyond a log.
            NSLog("ConfigMigration: failed to import \(legacy.path): \(error)")
        }
        #endif
    }

    /// Read the legacy config and keep only lines whose key is a configuration
    /// key Adeck still supports. Blank lines and comments are preserved;
    /// lines with an unsupported key are dropped.
    private static func filteredConfig(from url: URL) -> String {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        var kept: [String] = []
        for line in contents.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                kept.append(line)
                continue
            }
            let key = String(trimmed.prefix { $0 != "=" })
                .trimmingCharacters(in: .whitespaces)
            if isSupportedKey(key) {
                kept.append(line)
            }
        }
        return kept.joined(separator: "\n")
    }

    private static func isSupportedKey(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        return key.withCString { ptr in
            ghostty_config_key_is_valid(ptr, UInt(key.utf8.count))
        }
    }

    private static func isNonEmptyFile(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int
        else { return false }
        return size > 0
    }

    /// Show a modal asking whether to import the legacy config. Returns true if
    /// the user chose to import.
    private static func promptToImport(from legacy: URL) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Import your existing configuration?")
        alert.informativeText = String(localized: """
            Adeck found a configuration file from a previous version:

            \(legacy.path)

            Import it as your new config.adeck? Choosing “Don't Import” starts \
            with a fresh configuration.
            """)
        alert.addButton(withTitle: String(localized: "Import"))
        alert.addButton(withTitle: String(localized: "Don't Import"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}
