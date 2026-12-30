import Testing
@testable import PhotosBackupCore

@Suite struct MessagesChatAlbumTitleTests {
    private let first = "aaaa111122223333"
    private let second = "bbbb444455556666"

    @Test func namesTheAlbumAfterTheConversation() {
        #expect(MessagesChatAlbumTitle.titles(for: [first: "  Person \n\t A  "]) == [first: "Person A – iMessage"])
    }

    @Test func aConversationWithoutANameIsNamedByItsKey() {
        for name in [nil, "", "   \n ", "\u{200E}\u{200B}"] as [String?] {
            #expect(MessagesChatAlbumTitle.titles(for: [first: name]) == [first: "Conversation aaaa11 – iMessage"])
        }
    }

    @Test func conversationsSharingANameAreBothMarked() {
        let names: [String: String?] = [first: "Person A", second: " Person  A "]
        let titles = [first: "Person A – iMessage · aaaa", second: "Person A – iMessage · bbbb"]
        for _ in 0..<5 { #expect(MessagesChatAlbumTitle.titles(for: names) == titles) }
    }

    @Test func titlesStayDistinctWhenTheShortMarkCollides() {
        let other = "aaaa999999999999"
        let titles = MessagesChatAlbumTitle.titles(for: [first: "Person A", other: "Person A"])
        #expect(titles == [first: "Person A – iMessage · \(first)", other: "Person A – iMessage · \(other)"])
    }

    @Test func aLongNameKeepsTheTitleWithinOneHundredCharacters() {
        let long = String(repeating: "x", count: 500)
        let titles = MessagesChatAlbumTitle.titles(for: [first: long, second: long])
        #expect(titles.values.allSatisfy { $0.count <= 100 })
        #expect(Set(titles.values).count == 2)
    }
}
