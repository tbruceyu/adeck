import Foundation

public enum AdeckAppLanguage: String, CaseIterable, Sendable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    public static let defaultsKey = "appLanguage"
    public static let relaunchRequestedNotification = Notification.Name(
        "dev.adeck.mac.relaunchForLanguageChange"
    )

    public static func normalize(_ value: String?) -> AdeckAppLanguage {
        switch value {
        case "zh", "zh-Hans":
            .simplifiedChinese
        default:
            .english
        }
    }

    @discardableResult
    public static func loadAndMigrate() -> AdeckAppLanguage {
        let language = normalize(UserDefaults.standard.string(forKey: defaultsKey))
        UserDefaults.standard.set(language.rawValue, forKey: defaultsKey)
        return language
    }
}
