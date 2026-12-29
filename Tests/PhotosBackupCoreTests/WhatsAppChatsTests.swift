import Foundation
import Testing
@testable import PhotosBackupCore

/// Which chats are offered, how they are listed, and what is remembered about
/// them between launches.
@Suite struct WhatsAppChatsTests {
    private let first = "15550100@s.whatsapp.net"
    private let second = "15550101@s.whatsapp.net"

    @Test func hiddenAndRemovedChatsAreLeftOutAndArchivedOnesAreNot() throws {
        let fixture = try WhatsAppFixture()
        let archived = try fixture.chat("Chat A", jid: first, archived: true)
        let hidden = try fixture.chat("Chat B", jid: second, hidden: true)
        let removed = try fixture.chat("Chat C", jid: "15550102@s.whatsapp.net", removed: true)
        for (chat, path) in [(archived, "Media/a/0/0/a.jpg"), (hidden, "Media/b/0/0/b.jpg"), (removed, "Media/c/0/0/c.jpg")] {
            try fixture.media(chat: chat, path: path)
            try fixture.file(path, path)
        }
        let report = try fixture.scan()

        #expect(report.items.count == 1)
        #expect(report.items.first?.chatKeys == [AccountLibrary.reference(for: first)])
        // Not even read: a hidden chat's files are not hashed.
        #expect(report.hashed == 1)
        #expect(report.leftOutChats == 2)
        #expect(report.chats.map(\.isArchived) == [true, false, false])
        #expect(report.chats.map(\.isHidden) == [false, true, false])
        #expect(report.chats.map(\.isRemoved) == [false, false, true])
        #expect(report.listedChats.map(\.key) == [AccountLibrary.reference(for: first)])
        // Nor is its name carried out of the database.
        #expect(report.chats.filter(\.isLeftOut).allSatisfy { $0.name == nil })
    }

    @Test func aFileSharedWithAHiddenChatGoesToTheOtherChatOnly() throws {
        let fixture = try WhatsAppFixture()
        let open = try fixture.chat("Chat A", jid: first)
        let hidden = try fixture.chat("Chat A", jid: second, hidden: true)
        for (chat, path) in [(hidden, "Media/b/0/0/b.jpg"), (open, "Media/a/0/0/a.jpg")] {
            try fixture.media(chat: chat, path: path)
            try fixture.file(path, "same")
        }
        let report = try fixture.scan()
        #expect(report.items.map(\.chatKeys) == [[AccountLibrary.reference(for: first)]])
        // A namesake that is left out gives the title no suffix.
        #expect(report.listedChats.map(\.albumTitle) == ["WhatsApp – Chat A"])
    }

    @Test func chatsAreListedByMostMediaThenName() {
        let chats = [chat("k1", "Beta", photos: 1), chat("k2", "Alpha", photos: 1), chat("k3", "Gamma", photos: 1, videos: 4),
                     chat("k4", "Empty"), chat("k5", "Hidden", photos: 9, hidden: true)]
        #expect(WhatsAppChatList.listed(chats).map(\.key) == ["k3", "k2", "k1"])
    }

    @Test func searchIgnoresCaseAndAccents() {
        let chats = [chat("k1", "Chat Émile", photos: 1), chat("k2", "Chat B", photos: 1), chat("abcdef99", nil, photos: 1)]
        #expect(WhatsAppChatList.matching("emile", in: chats).map(\.key) == ["k1"])
        #expect(WhatsAppChatList.matching("  ", in: chats).count == 3)
        #expect(WhatsAppChatList.matching("abcdef", in: chats).map(\.key) == ["abcdef99"])
        #expect(chats[2].displayName == "Chat abcdef")
    }

    @Test func aChatSaysHowManyPhotosAndVideosItHas() {
        #expect(chat("k", "A", photos: 1, videos: 0).countsText == "1 photo, 0 videos")
        #expect(chat("k", "A", photos: 0, videos: 1).countsText == "0 photos, 1 video")
        #expect(chat("k", "A", photos: 1_200, videos: 2).countsText == "\(1_200.formatted()) photos, 2 videos")
    }

    @Test func everythingIsOffUntilTurnedOn() {
        var state = WhatsAppState()
        state.meet(["a", "b"])
        #expect(!state.includeNewChats)
        #expect(state.chatsOn.isEmpty)
        state.set(["a"], on: true)
        #expect(state.isOn("a") && !state.isOn("b"))
        state.set(["a", "b"], on: true)
        #expect(state.chatsOn == ["a", "b"])
        state.set(["a", "b"], on: false)
        #expect(state.chatsOn.isEmpty)
    }

    @Test func includeNewChatsTurnsOnOnlyChatsNeverSeen() {
        var state = WhatsAppState()
        state.meet(["a", "b"])
        state.set(["b"], on: true)
        state.includeNewChats = true
        state.meet(["a", "b", "c"])
        #expect(state.chatsOn == ["b", "c"])
        state.includeNewChats = false
        state.meet(["c", "d"])
        #expect(state.chatsOn == ["b", "c"])
    }

    @Test func theChoicesAndHashesAreKeptBetweenLaunches() throws {
        let fixture = try WhatsAppFixture()
        let session = try fixture.chat("Chat A", jid: first)
        try fixture.media(chat: session, path: "Media/a/0/0/a.jpg")
        try fixture.file("Media/a/0/0/a.jpg", "a")
        let report = try fixture.scan()

        let store = WhatsAppStore(url: fixture.root.appendingPathComponent("state/whatsapp.json"))
        #expect(try store.load() == WhatsAppState())
        var state = WhatsAppState()
        state.known = report.known
        state.meet(report.listedChats.map(\.key))
        state.set(report.listedChats.map(\.key), on: true)
        state.includeNewChats = true
        try store.save(state)
        let again = try store.load()
        #expect(again == state)
        #expect(try fixture.scan(known: again.known).hashed == 0)

        // Neither names nor addresses nor paths are written.
        let text = try #require(String(data: Data(contentsOf: store.url), encoding: .utf8))
        for secret in ["Chat A", "15550100", "Media", "a.jpg"] { #expect(!text.contains(secret)) }
    }

    @Test func aChatLeftOutInTheBackgroundIsStillOwedAfterARelaunch() throws {
        let fixture = try WhatsAppFixture()
        let store = WhatsAppStore(url: fixture.root.appendingPathComponent("whatsapp.json"))
        // A file written before the mark existed still loads.
        try Data(#"{"includeNewChats":true,"choices":{},"known":[]}"#.utf8).write(to: store.url)
        var state = try store.load()
        #expect(state.includeNewChats && state.owed == nil)
        state.owed = true
        try store.save(state)
        #expect(try store.load().owed == true)
    }

    @Test func aDamagedStateFileThrowsRatherThanReadingAsEmpty() throws {
        let fixture = try WhatsAppFixture()
        let store = WhatsAppStore(url: fixture.root.appendingPathComponent("whatsapp.json"))
        try Data("not json".utf8).write(to: store.url)
        #expect(throws: (any Error).self) { try store.load() }
    }

    @Test func onlyAFolderThatWasReadMayReplaceTheSavedOne() {
        #expect(WhatsAppFolderStatus.read(items: 0, chats: 0).mayBeKept)
        for status: WhatsAppFolderStatus in [.reading, .noData, .unreadable, .databaseUnreadable, .notKept] {
            #expect(!status.mayBeKept)
        }
    }

    private func chat(_ key: String, _ name: String?, photos: Int = 0, videos: Int = 0, hidden: Bool = false) -> WhatsAppChat {
        WhatsAppChat(key: key, name: name, albumTitle: "", photos: photos, videos: videos, skipped: WhatsAppSkips(), isHidden: hidden)
    }
}
