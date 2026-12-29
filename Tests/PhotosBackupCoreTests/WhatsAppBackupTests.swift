import Foundation
import Testing
@testable import PhotosBackupCore

/// The chats that are on, as albums for the planner and each account's record.
@Suite struct WhatsAppBackupTests {
    private let a = WhatsAppBackup.albumID(for: "a")
    private let b = WhatsAppBackup.albumID(for: "b")

    /// Chat "a" holds items 1 and 2, chat "b" holds 2 and 3.
    private var source: WhatsAppSource {
        WhatsAppSource(chats: [chat("a", "Chat A"), chat("b", "Chat B")],
                       items: [item(1, ["a"], at: 100), item(2, ["a", "b"], at: 200), item(3, ["b"], at: 300)])
    }

    @Test func onlyChatsThatAreOnBecomeAlbumsNewestFirst() {
        let albums = source.albums(on: ["a", "b"])
        #expect(albums.map(\.id) == [a, b])
        #expect(albums.map(\.title) == ["WhatsApp – Chat A", "WhatsApp – Chat B"])
        #expect(albums.map(\.assetIDs) == [["whatsapp:2", "whatsapp:1"], ["whatsapp:3", "whatsapp:2"]])
        #expect(albums.allSatisfy { $0.kind == .user })
        #expect(source.albums(on: ["b"]).map(\.id) == [b])
        #expect(source.albums(on: []).isEmpty)
        #expect(source.item("whatsapp:3")?.chatKeys == ["b"])
        #expect(WhatsAppBackup.isChatAlbum(a) && !WhatsAppBackup.isChatAlbum("picked"))
        #expect(WhatsAppBackup.chatKey(of: a) == "a")
        #expect(WhatsAppBackup.chatKey(of: "picked") == nil)
        #expect(WhatsAppBackup.isItem("whatsapp:1") && !WhatsAppBackup.isItem("8F0C/L0/001"))
    }

    @Test func anItemInTwoChatsUploadsOnceAndGoesIntoBoth() {
        var state = BackupState()
        let albums = source.albums(on: ["a", "b"])
        // Chat albums are planned with no regard to Mirror albums.
        #expect(plan(albums, state) == [
            .upload(albumID: a, albumTitle: "WhatsApp – Chat A", assetIDs: ["whatsapp:2", "whatsapp:1"]),
            .upload(albumID: b, albumTitle: "WhatsApp – Chat B", assetIDs: ["whatsapp:3"]),
        ])
        record(&state, ["whatsapp:1", "whatsapp:2", "whatsapp:3"])
        state.recordAlbum(a, googleAlbumID: "A", added: ["whatsapp:1", "whatsapp:2"], members: albums[0].assetIDs)
        state.recordAlbum(b, googleAlbumID: "B", added: ["whatsapp:3"], members: albums[1].assetIDs)
        #expect(plan(albums, state) == [
            .addToAlbum(albumID: b, albumTitle: "WhatsApp – Chat B", assetIDs: ["whatsapp:2"], mediaKeys: ["key-whatsapp:2"]),
        ])
    }

    @Test func eachAccountIsPlannedAgainstItsOwnRecord() {
        var has = BackupState()
        record(&has, ["whatsapp:1", "whatsapp:2"])
        has.recordAlbum(a, googleAlbumID: "A", added: ["whatsapp:1", "whatsapp:2"], members: [])
        let albums = source.albums(on: ["a"])
        #expect(plan(albums, has).isEmpty)
        #expect(plan(albums, BackupState()) == [
            .upload(albumID: a, albumTitle: "WhatsApp – Chat A", assetIDs: ["whatsapp:2", "whatsapp:1"]),
        ])
    }

    @Test func theSelectionOfPhotosAlbumsIsNeverChanged() {
        var state = BackupState()
        state.selectedAlbumIDs = ["photos-album"]
        _ = plan(source.albums(on: ["a"]), state)
        _ = WhatsAppBackup.rebaseline(&state, albums: source.albums(on: ["a"]))
        #expect(state.selectedAlbumIDs == ["photos-album"])
    }

    @Test func theRememberedAlbumWinsOverTodaysTitle() {
        var state = BackupState()
        record(&state, ["whatsapp:1"])
        state.recordAlbum(a, googleAlbumID: "A", added: ["whatsapp:1"], members: [])
        // A later namesake changes the title the rule would give.
        let renamed = WhatsAppSource(chats: [chat("a", "Chat A · 1234")], items: [item(1, ["a"], at: 1), item(4, ["a"], at: 2)])
        let albums = renamed.albums(on: ["a"])
        #expect(plan(albums, state) == [.upload(albumID: a, albumTitle: "WhatsApp – Chat A · 1234", assetIDs: ["whatsapp:4"])])
        #expect(state.albumTarget(for: a, title: albums[0].title).id == "A")
    }

    @Test func moreThanTwentyFiveIntoAnExistingAlbumWaitsAndTheFirstFillDoesNot() {
        let many = WhatsAppSource(chats: [chat("a", "Chat A")], items: (1...30).map { item($0, ["a"], at: Double($0)) })
        let albums = many.albums(on: ["a"])
        var state = BackupState()
        #expect(plan(albums, state).map(assetCount) == [30])
        #expect(WhatsAppBackup.heldAdds(albums: albums, state: state).isEmpty)
        // The album is created with a part; the rest were members then.
        record(&state, ["whatsapp:30"])
        state.recordAlbum(a, googleAlbumID: "A", added: ["whatsapp:30"], members: albums[0].assetIDs)
        #expect(WhatsAppBackup.heldAdds(albums: albums, state: state).isEmpty)

        var linked = BackupState()
        record(&linked, ["whatsapp:100"])
        linked.recordAlbum(a, googleAlbumID: "A", added: ["whatsapp:100"], members: [])
        #expect(WhatsAppBackup.heldAdds(albums: albums, state: linked).map(\.assetIDs.count) == [30])
        // Held items still go to the library, not into the album.
        #expect(plan(albums, linked) == [.upload(albumID: a, albumTitle: nil, assetIDs: albums[0].assetIDs)])
    }

    @Test func heldNoticesAreMadeForChatsAlone() {
        let many = WhatsAppSource(chats: [chat("a", "Chat A")], items: (1...30).map { item($0, ["a"], at: Double($0)) })
        var linked = BackupState()
        linked.recordAlbum(a, googleAlbumID: "A", added: [], members: [])
        linked.mirrors[a]?.knownAssetIDs = []
        let account = BackupAccount(id: "one@example.com", email: "one@example.com", stateFile: "state.json", addedAt: Date(), storageChecked: true)
        let notices = WhatsAppBackup.heldNotices(albums: many.albums(on: ["a"]), accounts: [account]) { _ in linked }
        #expect(notices.map(\.count) == [30])
    }

    @Test func aLinkedChatAlbumWithNoRecordIsGivenOne() {
        var state = BackupState()
        state.mirrors[a] = AlbumMirror(googleAlbumID: "A")
        let albums = source.albums(on: ["a"])
        #expect(WhatsAppBackup.rebaseline(&state, albums: albums).map(\.count) == [2])
        #expect(state.mirrors[a]?.knownAssetIDs == ["whatsapp:1", "whatsapp:2"])
    }

    @Test func aChatIsNeverNamedOutsideItsOwnScreens() {
        #expect(WhatsAppBackup.spokenTitle(albumID: a, title: "WhatsApp – Chat A") == "a WhatsApp chat")
        #expect(WhatsAppBackup.spokenTitle(albumID: "8F0C", title: "Iceland") == "\u{201C}Iceland\u{201D}")
    }

    @Test func chatItemsCountAsWorkButTheChatsNotAsAlbums() {
        var state = BackupState()
        record(&state, ["whatsapp:2"])
        let photos = BackupSummary(backedUp: 5, pending: 1, selectedAlbums: 2)
        let summary = WhatsAppBackup.summary(photos, chats: source.albums(on: ["a", "b"]), state: state)
        #expect(summary == BackupSummary(backedUp: 6, pending: 3, selectedAlbums: 2))
    }

    @Test func theSourceIsCountedAsUploadedWaitingAndFailed() {
        var first = BackupState()
        var second = BackupState()
        record(&first, ["whatsapp:1", "whatsapp:2"])
        record(&second, ["whatsapp:1"])
        let albums = source.albums(on: ["a", "b"])
        #expect(WhatsAppBackup.counts(albums: albums, records: [first, second], failed: ["whatsapp:3", "other"])
            == WhatsAppCounts(uploaded: 1, waiting: 1, failed: 1))
        #expect(WhatsAppBackup.counts(albums: albums, records: [], failed: [])
            == WhatsAppCounts(uploaded: 0, waiting: 3, failed: 0))
    }

    @Test func anItemIsDatedByItsMessageElseByItsFile() throws {
        let fixture = try WhatsAppFixture()
        let session = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        for (path, date) in [("Media/a/0/0/dated.jpg", 700_000_000), ("Media/a/0/0/undated.jpg", nil)] as [(String, Double?)] {
            try fixture.media(chat: session, path: path, date: date)
            let file = try fixture.file(path, path)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: file.path)
        }
        let items = try fixture.scan().items
        #expect(items.map(\.timestamp) == [Date(timeIntervalSinceReferenceDate: 700_000_000), Date(timeIntervalSince1970: 1_600_000_000)])
        #expect(items.map(\.bytes) == [21, 23])
    }

    @Test func aFileIsCheckedAgainBeforeItIsSent() throws {
        let fixture = try WhatsAppFixture()
        let session = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        try fixture.media(chat: session, path: "Media/a/0/0/a.jpg")
        let file = try fixture.file("Media/a/0/0/a.jpg", "first")
        let item = try #require(try fixture.scan().items.first)
        #expect(item.check() == .ready)
        try Data("other".utf8).write(to: file)
        #expect(item.check() == .changed)
        try FileManager.default.removeItem(at: file)
        #expect(item.check() == .gone)
    }

    private func plan(_ albums: [AlbumSnapshot], _ state: BackupState) -> [PlannedStep] {
        WhatsAppBackup.plan(albums: albums, state: state, batchSize: 50, excludingAssets: [], excludingAlbums: [], albumAddsThisRun: [:])
    }

    private func assetCount(_ step: PlannedStep) -> Int {
        if case let .upload(_, title, assets) = step, title != nil { assets.count } else { 0 }
    }

    private func record(_ state: inout BackupState, _ ids: [String]) {
        for id in ids { state.recordUpload(assetID: id, mediaKey: "key-\(id)", existing: false) }
    }

    private func chat(_ key: String, _ name: String) -> WhatsAppChat {
        WhatsAppChat(key: key, name: name, albumTitle: "WhatsApp – \(name)", photos: 1, videos: 0, skipped: WhatsAppSkips())
    }

    private func item(_ number: Int, _ chats: Set<String>, at time: Double) -> WhatsAppMediaItem {
        WhatsAppMediaItem(id: "whatsapp:\(number)", url: URL(fileURLWithPath: "/nowhere/\(number).jpg"), kind: .photo,
                          date: Date(timeIntervalSince1970: time), modified: Date(timeIntervalSince1970: 0), bytes: 1, chatKeys: chats)
    }
}
