import AppKit
import UniformTypeIdentifiers

struct QPBackupPayload: Codable {
    var version: Int
    var favorites: [String]
    var aliases: [QPAlias]
    var customCommands: [QPCustomCommand]
    var quicklinks: [QPQuicklink]
    var snippets: [[String: String]]
    var dirHistory: [String]
    var calcHistoryData: Data?
    /// Legacy string field retained only for backward-compatible decoding.
    var calcHistory: String?
    var hotkeyKeyCode: Int?
    var hotkeyModifiers: Int?
    var perAppHotkeys: [QPHotkeyBinding]?
    var commandHotkeys: [QPHotkeyBinding]?
    var featureFlags: [String: Bool]?
}

enum QPBackup {
    private static let featureFlagKeys: [String] = [
        QPKeys.featureWindowCommands,
        QPKeys.featureSystemActions,
        QPKeys.featureFileSearch,
        QPKeys.featureSlashSkills,
        QPKeys.featureNotes,
        QPKeys.featureHyperKey,
        QPKeys.featureInputSource,
    ]

    @MainActor
    static func exportSettings() {
        var flags: [String: Bool] = [:]
        for key in featureFlagKeys {
            if let value = UserDefaults.standard.object(forKey: key) as? Bool {
                flags[key] = value
            }
        }
        let payload = QPBackupPayload(
            version: 2,
            favorites: QPFavorites.all(),
            aliases: QPAliases.all(),
            customCommands: QPCustomCommands.all(),
            quicklinks: QPQuicklinks.all(),
            snippets: AL.loadSnippets().compactMap { json in
                guard let id = json["id"] as? String,
                      let name = json["name"] as? String,
                      let expansion = json["expansion"] as? String
                else { return nil }
                return [
                    "id": id,
                    "name": name,
                    "keyword": (json["keyword"] as? String) ?? "",
                    "expansion": expansion,
                ]
            },
            dirHistory: ALDirectoryHistory.all(),
            calcHistoryData: UserDefaults.standard.data(forKey: "AgenticLauncher.calcHistory"),
            calcHistory: nil,
            hotkeyKeyCode: UserDefaults.standard.object(forKey: ALHotkey.keyCodeDefaultsKey) as? Int,
            hotkeyModifiers: UserDefaults.standard.object(forKey: ALHotkey.modifiersDefaultsKey) as? Int,
            perAppHotkeys: QPJSONStore.load([QPHotkeyBinding].self, key: QPKeys.perAppHotkeys, fallback: []),
            commandHotkeys: QPJSONStore.load([QPHotkeyBinding].self, key: QPKeys.commandHotkeys, fallback: []),
            featureFlags: flags
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "adeck-quickpalette.json"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? data.write(to: url, options: .atomic)
    }

    @MainActor
    static func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(QPBackupPayload.self, from: data)
        else { return }

        QPFavorites.save(payload.favorites)
        QPAliases.save(payload.aliases)
        QPCustomCommands.save(payload.customCommands)
        QPQuicklinks.save(payload.quicklinks)
        if !payload.snippets.isEmpty {
            AL.saveSnippets(payload.snippets)
            ALSnippetExpander.shared.reloadSnippets()
        }
        if !payload.dirHistory.isEmpty {
            UserDefaults.standard.set(payload.dirHistory, forKey: "AgenticLauncher.dirHistory")
        }
        if let calcData = payload.calcHistoryData {
            UserDefaults.standard.set(calcData, forKey: "AgenticLauncher.calcHistory")
        } else if let legacyCalc = payload.calcHistory?.data(using: .utf8) {
            UserDefaults.standard.set(legacyCalc, forKey: "AgenticLauncher.calcHistory")
        }
        if let perApp = payload.perAppHotkeys {
            QPJSONStore.save(perApp, key: QPKeys.perAppHotkeys)
        }
        if let cmdKeys = payload.commandHotkeys {
            QPJSONStore.save(cmdKeys, key: QPKeys.commandHotkeys)
        }
        if let flags = payload.featureFlags {
            for (key, value) in flags where featureFlagKeys.contains(key) {
                UserDefaults.standard.set(value, forKey: key)
            }
            NotificationCenter.default.post(name: .agenticLauncherFeaturesDidChange, object: nil)
        }
        if let code = payload.hotkeyKeyCode {
            UserDefaults.standard.set(code, forKey: ALHotkey.keyCodeDefaultsKey)
        }
        if let mods = payload.hotkeyModifiers {
            UserDefaults.standard.set(mods, forKey: ALHotkey.modifiersDefaultsKey)
            NotificationCenter.default.post(name: .agenticLauncherHotkeyDidChange, object: nil)
        }
    }
}
