import Foundation

/// UserDefaults keys owned by the isolated QuickPalette engine.
/// Settings UI must use the same literals.
enum QPKeys {
    static let favorites = "AgenticLauncher.favorites"
    static let aliases = "AgenticLauncher.aliases"
    static let customCommands = "AgenticLauncher.customCommands"
    static let quicklinks = "AgenticLauncher.quicklinks"
    static let perAppHotkeys = "AgenticLauncher.perAppHotkeys"
    static let commandHotkeys = "AgenticLauncher.commandHotkeys"
    static let featureFileSearch = "AgenticLauncher.featureFileSearch"
    static let featureSlashSkills = "AgenticLauncher.featureSlashSkills"
    static let featureNotes = "AgenticLauncher.featureNotes"
    static let featureSystemActions = "AgenticLauncher.featureSystemActions"
    static let featureWindowCommands = "AgenticLauncher.featureWindowCommands"
    static let featureHyperKey = "AgenticLauncher.featureHyperKey"
    static let featureInputSource = "AgenticLauncher.featureInputSource"
    static let paletteInputSourceID = "AgenticLauncher.paletteInputSourceID"
    static let currencyRates = "AgenticLauncher.currencyRates"
    static let currencyRatesAt = "AgenticLauncher.currencyRatesAt"

    static var fileSearchEnabled: Bool {
        UserDefaults.standard.object(forKey: featureFileSearch) as? Bool ?? true
    }
    static var slashSkillsEnabled: Bool {
        UserDefaults.standard.bool(forKey: featureSlashSkills)
    }
    static var notesEnabled: Bool {
        UserDefaults.standard.object(forKey: featureNotes) as? Bool ?? true
    }
    static var systemActionsEnabled: Bool {
        UserDefaults.standard.object(forKey: featureSystemActions) as? Bool ?? true
    }
    static var windowCommandsEnabled: Bool {
        UserDefaults.standard.object(forKey: featureWindowCommands) as? Bool ?? true
    }
    static var hyperKeyEnabled: Bool {
        UserDefaults.standard.bool(forKey: featureHyperKey)
    }
    static var inputSourceEnabled: Bool {
        UserDefaults.standard.bool(forKey: featureInputSource)
    }
}
