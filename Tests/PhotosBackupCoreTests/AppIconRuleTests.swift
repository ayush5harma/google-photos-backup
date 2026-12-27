import Testing
@testable import PhotosBackupCore

@Suite struct AppIconRuleTests {
    @Test func theSystemDrawsTheIconWhereItReadsTheCatalog() {
        #expect(!AppIconRule.appDrawsDockIcon(systemMajor: 26, bundleNamesCatalogIcon: true))
        #expect(!AppIconRule.appDrawsDockIcon(systemMajor: 27, bundleNamesCatalogIcon: true))
    }

    @Test func anOlderSystemKeepsTheAppsOwnDarkTile() {
        #expect(AppIconRule.appDrawsDockIcon(systemMajor: 14, bundleNamesCatalogIcon: true))
        #expect(AppIconRule.appDrawsDockIcon(systemMajor: 15, bundleNamesCatalogIcon: true))
    }

    @Test func aBuildWithoutTheCatalogKeepsTheAppsOwnDarkTile() {
        #expect(AppIconRule.appDrawsDockIcon(systemMajor: 27, bundleNamesCatalogIcon: false))
    }
}
