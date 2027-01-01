import Testing
@testable import Adeck

@Suite
struct QPSearchTests {
    @Test func generatesChinesePinyinAliases() {
        let aliases = QPSearch.transliteratedAliases("飞连")

        #expect(aliases.contains("fei lian"))
        #expect(aliases.contains("feilian"))
        #expect(aliases.contains("fl"))
    }

    @Test func compactPinyinAndInitialsMatch() {
        let aliases = QPSearch.transliteratedAliases("飞连")

        #expect(aliases.contains { QPSearch.match(query: "feilian", candidate: $0) != nil })
        #expect(aliases.contains { QPSearch.match(query: "fl", candidate: $0) != nil })
    }

    @Test func skipsTransliterationForASCIIOnlyNames() {
        #expect(QPSearch.transliteratedAliases("CorpLink").isEmpty)
    }

    @Test func catalogIncludesNewAgentSessionAndSearchOnlyCheckForUpdates() {
        #expect(QPCommandID.newAgentSession.showsOnEmptyQuery)
        #expect(!QPCommandID.checkForUpdates.showsOnEmptyQuery)

        #expect(QPCommandID.newAgentSession.aliases.contains {
            QPSearch.score(query: "新建", candidate: $0) != nil
        })
        #expect(QPCommandID.checkForUpdates.aliases.contains {
            QPSearch.score(query: "检查更新", candidate: $0) != nil
        })
    }

    @Test func dynamicUpdateItemPromotesInstallableUpdates() {
        let idle = QPCatalog.dynamicUpdateItem(
            isInstallable: false,
            isReadyToInstall: false,
            statusText: "",
            badge: nil,
            iconName: nil,
            query: ""
        )
        #expect(idle == nil)

        let available = QPCatalog.dynamicUpdateItem(
            isInstallable: true,
            isReadyToInstall: false,
            statusText: "Update Available: 1.2.3",
            badge: "1.2.3",
            iconName: "arrow.down.circle.fill",
            query: ""
        )
        #expect(available?.item.id == QPCommandID.checkForUpdates.rawValue)
        #expect(available?.item.category == "1.2.3")
        #expect(available?.item.accentColor == .green)

        let ready = QPCatalog.dynamicUpdateItem(
            isInstallable: true,
            isReadyToInstall: true,
            statusText: "Restart to Complete Update",
            badge: "1.2.3",
            iconName: "arrow.clockwise.circle.fill",
            query: "更新"
        )
        #expect(ready?.item.id == QPCommandID.checkForUpdates.rawValue)
        #expect(ready?.item.title == String(localized: "Install and Relaunch"))
    }
}
