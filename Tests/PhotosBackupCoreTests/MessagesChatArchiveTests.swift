import CryptoKit
import Foundation
import Testing
@testable import PhotosBackupCore

/// What a Messages conversation's album asks of the shared rules: the bridge
/// words, the record of an upload, and the archive step WhatsApp chats use.
@MainActor @Suite struct MessagesChatArchiveTests {
    private static let album = "messages-chat:0123456789abcdef"

    private static func id(_ name: String) -> String {
        "messages:" + SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha1(_ name: String) -> Data { Data(Insecure.SHA1.hash(data: Data(name.utf8))) }

    /// A record with `names` uploaded as new and filed in the conversation's album.
    private static func filed(_ names: [String], keepingHashes: Bool = true) -> BackupState {
        var state = BackupState()
        for name in names {
            state.recordUpload(assetID: id(name), mediaKey: "key-\(name)", existing: false, sha1: keepingHashes ? sha1(name) : nil)
        }
        state.recordAlbum(album, googleAlbumID: "G", added: names.map(id))
        return state
    }

    private static func snapshot(_ names: [String]) -> AlbumSnapshot {
        AlbumSnapshot(id: album, title: "Someone – iMessage", kind: .user, assetIDs: names.map(id))
    }

    // MARK: - Bridge words

    @Test func aChatAlbumIsCreatedOnceAndAPhotosAlbumAsBefore() throws {
        let state = BackupState()
        #expect(state.splittingAlbumTarget(for: Self.album, title: "T").retryCreate == false)
        #expect(state.splittingAlbumTarget(for: "whatsapp-chat:abc", title: "T").retryCreate == false)
        #expect(state.splittingAlbumTarget(for: "trip", title: "Trip") == AlbumTarget(id: nil, name: "Trip", splitMissing: true))

        let request = BridgeRequest.addToAlbum("auth", mediaKeys: ["k"], album: state.splittingAlbumTarget(for: Self.album, title: "T"))
        let json = try #require(JSONSerialization.jsonObject(with: request.encoded()) as? [String: Any])
        let target = try #require(json["album"] as? [String: Any])
        #expect(target["retry_create"] as? Bool == false)
        let plain = BridgeRequest.addToAlbum("auth", mediaKeys: ["k"], album: state.splittingAlbumTarget(for: "trip", title: "Trip"))
        let plainJSON = try #require(JSONSerialization.jsonObject(with: plain.encoded()) as? [String: Any])
        #expect((plainJSON["album"] as? [String: Any])?["retry_create"] == nil)
    }

    @Test func theArchiveRequestCarriesDedupKeysAndItsAnswersDecode() throws {
        let request = BridgeRequest.archive("auth", dedupKeys: ["a", "b"])
        let json = try #require(JSONSerialization.jsonObject(with: request.encoded()) as? [String: Any])
        #expect(json["command"] as? String == "archive")
        #expect(json["auth_data"] as? String == "auth")
        #expect(json["dedup_keys"] as? [String] == ["a", "b"])
        #expect(json["media_keys"] == nil)

        #expect(try BridgeEvent.decode(Data(#"{"type":"archived","v":1,"dedup_keys":["a","b"]}"#.utf8)) == .archived(dedupKeys: ["a", "b"]))
        #expect(try BridgeEvent.decode(Data(#"{"type":"archive_failed","v":1,"dedup_keys":["a"],"message":"400 Client Error"}"#.utf8))
                == .archiveFailed(dedupKeys: ["a"], message: "400 Client Error"))
    }

    // MARK: - The record

    @Test func aMessagesItemCarriesTheDateOfItsMessage() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(MessagesMediaItem(id: "messages:aa", path: "/x", filename: "f.jpg").date == nil)
        #expect(MessagesMediaItem(id: "messages:aa", path: "/x", filename: "f.jpg", date: date).date == date)
    }

    @Test func aStagedCopyGivesBothHashesAndADamagedDateIsNotBelieved() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("hashes-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("one".utf8).write(to: file)
        let hashes = try #require(MessagesMediaScanner.contentHashes(of: file))
        #expect(hashes.sha256 == MessagesMediaScanner.contentHash(of: file))
        #expect(hashes.sha1 == Self.sha1("one"))

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(MessagesMediaScanner.isBelievable(Date(timeIntervalSince1970: 1_600_000_000), now: now))
        #expect(!MessagesMediaScanner.isBelievable(Date(timeIntervalSince1970: 1000), now: now))
        #expect(!MessagesMediaScanner.isBelievable(now.addingTimeInterval(2 * 86_400), now: now))
    }

    /// 2026-12-31: a Messages item's own SHA-1, once kept, must not read as a
    /// Photos item's and keep the item in the main view for good.
    @Test func aMessagesItemsHashIsNotAPhotosHash() {
        var state = Self.filed(["one"])
        state.recordUpload(assetID: "photo-1", mediaKey: "p", existing: false, sha1: Self.sha1("photo"))
        #expect(state.photoHashes == [Self.sha1("photo")])
    }

    @Test func aPhotosRecordThatChangesKeepsItsMessagesCopyForGood() {
        var state = Self.filed(["one"])
        state.recordUpload(assetID: "photo-1", mediaKey: "key-one", existing: true)
        // The Photos asset is edited and stored as a new item: what kept the
        // conversation's copy in the main view is about to go.
        state.recordUpload(assetID: "photo-1", mediaKey: "other", existing: false)
        #expect(state.neverArchived == [Self.id("one")])
    }

    @Test func anOlderRecordsFileIsReadForItsHashOnlyWhileItHoldsTheSameBytes() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("read-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("one".utf8).write(to: file)
        let item = MessagesMediaItem(id: Self.id("one"), path: file.path, filename: "f.jpg")
        #expect(item.archiveRead() == .read(Self.sha1("one")))
        try Data("other".utf8).write(to: file)
        #expect(item.archiveRead() == .gone, "other bytes are not this item")
        try FileManager.default.removeItem(at: file)
        #expect(item.archiveRead() == .gone)
    }

    // MARK: - What is due

    @Test func whatTheAlbumConfirmedAndGoogleLackedIsDue() {
        var state = Self.filed(["one", "two"])
        state.recordUpload(assetID: Self.id("had"), mediaKey: "key-had", existing: true)
        state.recordUpload(assetID: Self.id("loose"), mediaKey: "key-loose", existing: false)
        state.recordAlbum(Self.album, googleAlbumID: "G", added: [Self.id("had")])
        let due = WhatsAppArchive.due(albums: [Self.snapshot(["one", "two", "had", "loose"])], state: state)
        #expect(due == [[Self.id("one"), Self.id("two")]], "not what Google already had, and not what is not in the album yet")
    }

    @Test func anItemThatIsAlsoAPhotosItemStaysInTheMainView() {
        var state = Self.filed(["one", "two"])
        state.recordUpload(assetID: "photo-1", mediaKey: "key-one", existing: true)
        #expect(WhatsAppArchive.due(albums: [Self.snapshot(["one", "two"])], state: state) == [[Self.id("two")]])
    }

    @Test func nothingIsDueBeforeTheAlbumExists() {
        var state = BackupState()
        state.recordUpload(assetID: Self.id("one"), mediaKey: "k", existing: false, sha1: Self.sha1("one"))
        #expect(WhatsAppArchive.due(albums: [Self.snapshot(["one"])], state: state).isEmpty)
    }

    // MARK: - The step

    @MainActor final class Run {
        var states: [String: BackupState]
        var calls: [[String]] = []
        var answer: @MainActor ([String]) throws(GooglePhotosError) -> Void = { _ in }
        var on: Set<String> = ["0123456789abcdef"]
        var reads: [String] = []
        var read: (String) -> ChatArchiveRead = { _ in .unreadable }

        init(_ state: BackupState) { states = ["p": state] }

        func archive(_ albums: [AlbumSnapshot]) async -> WhatsAppArchive.Outcome {
            let chats = ChatArchiveChats(albums: albums, chatKey: { MessagesChatBackup.chatKey(of: $0) }, sha1: { id in
                self.reads.append(id)
                return self.read(id)
            })
            let host = WhatsAppArchiveHost(isOn: { true }, isHalting: { false }, isHeld: { _ in false }, chatsOn: { self.on },
                                           record: { self.states[$0] ?? BackupState() },
                                           keep: { account, change in
                                               var state = self.states[account] ?? BackupState()
                                               change(&state)
                                               self.states[account] = state
                                           },
                                           archive: { _, keys throws(GooglePhotosError) in
                                               self.calls.append(keys)
                                               try self.answer(keys)
                                           })
            return await WhatsAppArchive.run(accounts: ["p"], chats: chats, photos: [], host: host)
        }
    }

    @Test func aConversationsFiledItemsAreArchivedByTheirKeptHashes() async {
        let run = Run(Self.filed(["one", "two"]))
        let outcome = await run.archive([Self.snapshot(["one", "two"])])
        #expect(run.calls == [[WhatsAppArchive.dedupKey(sha1: Self.sha1("one")), WhatsAppArchive.dedupKey(sha1: Self.sha1("two"))]])
        #expect(run.reads.isEmpty, "a kept hash needs no file")
        #expect(outcome == WhatsAppArchive.Outcome(archived: 2))
        #expect(run.states["p"]?.uploaded[Self.id("one")]?.archived == true)
        #expect(await run.archive([Self.snapshot(["one", "two"])]) == WhatsAppArchive.Outcome(), "nothing is asked twice")
    }

    /// Uploads from before the hash was kept: the file is read once, and one
    /// that is gone has nothing to be archived by.
    @Test func anOlderRecordIsReadOnceAndAGoneFileIsWrittenOff() async {
        let run = Run(Self.filed(["old", "gone"], keepingHashes: false))
        run.read = { $0 == Self.id("old") ? .read(Self.sha1("old")) : .gone }
        let outcome = await run.archive([Self.snapshot(["old", "gone"])])
        #expect(run.calls == [[WhatsAppArchive.dedupKey(sha1: Self.sha1("old"))]])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 1, unarchivable: 1))
        #expect(run.states["p"]?.uploaded[Self.id("old")]?.sha1 == Self.sha1("old"))
        #expect(run.states["p"]?.uploaded[Self.id("gone")]?.unarchivable == true)
    }

    @Test func aConversationTurnedOffIsLeftAlone() async {
        let run = Run(Self.filed(["one"]))
        run.on = []
        let outcome = await run.archive([Self.snapshot(["one"])])
        #expect(run.calls.isEmpty)
        #expect(outcome == WhatsAppArchive.Outcome())
    }
}
