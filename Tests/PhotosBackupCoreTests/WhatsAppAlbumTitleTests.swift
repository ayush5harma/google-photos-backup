import Testing
@testable import PhotosBackupCore

@Suite struct WhatsAppAlbumTitleTests {
    private let first = "aaaa111122223333"
    private let second = "bbbb444455556666"

    @Test func namesTheAlbumAfterTheChat() {
        #expect(WhatsAppAlbumTitle.titles(for: [first: "Chat A"]) == [first: "WhatsApp – Chat A"])
    }

    @Test func trimsAndCollapsesSpaceAndNewlines() {
        #expect(WhatsAppAlbumTitle.titles(for: [first: "  Chat \n\t A  "]) == [first: "WhatsApp – Chat A"])
        #expect(WhatsAppAlbumTitle.cleaned("Chat\r\nA") == "Chat A")
    }

    @Test func aChatWithoutANameIsNamedByItsKey() {
        for name in [nil, "", "   \n ", "\u{200E}\u{200B}"] as [String?] {
            #expect(WhatsAppAlbumTitle.titles(for: [first: name]) == [first: "WhatsApp – Chat aaaa11"])
        }
    }

    @Test func chatsSharingANameAreBothMarkedTheSameWayEveryTime() {
        let names: [String: String?] = [first: "Chat A", second: " Chat  A "]
        let titles = [first: "WhatsApp – Chat A · aaaa", second: "WhatsApp – Chat A · bbbb"]
        for _ in 0..<5 { #expect(WhatsAppAlbumTitle.titles(for: names) == titles) }
    }

    @Test func titlesStayDistinctWhenTheShortMarkCollides() {
        let other = "aaaa999999999999"
        let titles = WhatsAppAlbumTitle.titles(for: [first: "Chat A", other: "Chat A"])
        #expect(Set(titles.values).count == 2)
        // A chat that is really called what an unnamed one is given.
        let taken = WhatsAppAlbumTitle.titles(for: [first: nil, second: "Chat aaaa11"])
        #expect(Set(taken.values).count == 2)
    }

    @Test func aLongNameIsCutToOneHundredCharactersAtMost() {
        let long = String(repeating: "x", count: 500)
        let titles = WhatsAppAlbumTitle.titles(for: [first: long, second: long])
        #expect(titles.values.allSatisfy { $0.count <= 100 })
        #expect(Set(titles.values).count == 2)
    }
}
