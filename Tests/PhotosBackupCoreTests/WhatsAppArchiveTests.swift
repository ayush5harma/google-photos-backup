import Foundation
import Testing
@testable import PhotosBackupCore

/// Which chat items leave Google Photos' main view, and when.
@Suite struct WhatsAppArchiveTests {
    private let a = WhatsAppBackup.albumID(for: "a")
    private let b = WhatsAppBackup.albumID(for: "b")

    /// Chat "a" holds items 1 and 2, chat "b" holds 2 and 3.
    private var albums: [AlbumSnapshot] {
        [AlbumSnapshot(id: a, title: "A", kind: .user, assetIDs: ["whatsapp:1", "whatsapp:2"]),
         AlbumSnapshot(id: b, title: "B", kind: .user, assetIDs: ["whatsapp:2", "whatsapp:3"])]
    }

    /// Everything uploaded and in its albums.
    private var filed: BackupState {
        var state = BackupState()
        for id in ["whatsapp:1", "whatsapp:2", "whatsapp:3"] {
            state.recordUpload(assetID: id, mediaKey: "key-\(id)", existing: false)
        }
        state.recordAlbum(a, googleAlbumID: "A", added: ["whatsapp:1", "whatsapp:2"], members: albums[0].assetIDs)
        state.recordAlbum(b, googleAlbumID: "B", added: ["whatsapp:2", "whatsapp:3"], members: albums[1].assetIDs)
        return state
    }

    @Test func whatIsInItsAlbumIsDueOnceChatByChat() {
        #expect(WhatsAppArchive.due(albums: albums, state: filed) == [["whatsapp:1", "whatsapp:2"], ["whatsapp:3"]])
    }

    @Test func nothingIsDueBeforeGoogleConfirmedItInItsAlbum() {
        var state = BackupState()
        for id in ["whatsapp:1", "whatsapp:2", "whatsapp:3"] { state.recordUpload(assetID: id, mediaKey: "key-\(id)", existing: false) }
        // No album yet, as after an unanswered create.
        #expect(WhatsAppArchive.due(albums: albums, state: state).isEmpty)
        // Item 2 is still to go into chat b, and item 3 is held back there.
        state.recordAlbum(a, googleAlbumID: "A", added: ["whatsapp:1", "whatsapp:2"], members: albums[0].assetIDs)
        state.recordAlbum(b, googleAlbumID: "B", added: [String](), members: [])
        state.holdAlbumAdds(b, assetIDs: ["whatsapp:3"])
        #expect(WhatsAppArchive.due(albums: albums, state: state) == [["whatsapp:1"]])
        // Taken as known without being sent is not "in the album".
        state.skipAlbumAdds(b, assetIDs: ["whatsapp:2", "whatsapp:3"])
        #expect(WhatsAppArchive.due(albums: albums, state: state) == [["whatsapp:1"]])
    }

    @Test func whatWasConfirmedIsNotDueAgainAndAForgottenUploadIsDueAfresh() {
        var state = filed
        state.markArchived(["whatsapp:1", "whatsapp:3", "whatsapp:9"])
        #expect(WhatsAppArchive.due(albums: albums, state: state) == [["whatsapp:2"]])
        #expect(state.uploaded["whatsapp:9"] == nil)
    }

    /// A photo saved to the camera roll must not leave the main view because
    /// it was also sent in a chat: the same bytes get the same media key.
    @Test func whatIsAlsoAPhotosItemIsNeverDue() {
        var state = filed
        state.recordUpload(assetID: "8F0C/L0/001", mediaKey: "key-whatsapp:1", existing: false)
        #expect(WhatsAppArchive.due(albums: albums, state: state) == [["whatsapp:2"], ["whatsapp:3"]])
    }

    /// What was in Google before the chat sent it stays as it was there: it
    /// may be a camera-roll photo another app or device backed up.
    @Test func whatGoogleAlreadyHadIsNeverDue() {
        var state = filed
        state.recordUpload(assetID: "whatsapp:1", mediaKey: "key-whatsapp:1", existing: true)
        state.recordAlbum(a, googleAlbumID: "A", added: ["whatsapp:1"])
        #expect(WhatsAppArchive.due(albums: albums, state: state) == [["whatsapp:2"], ["whatsapp:3"]])
    }

    /// The request names bytes, so the bytes are what is compared.
    @Test func aPhotosItemWithTheSameBytesUnderAnotherKeyIsNeverDue() {
        var state = BackupState()
        for id in ["whatsapp:1", "whatsapp:2", "whatsapp:3"] {
            state.recordUpload(assetID: id, mediaKey: "key-\(id)", existing: false, sha1: sha(id))
        }
        state.recordAlbum(a, googleAlbumID: "A", added: ["whatsapp:1", "whatsapp:2"], members: albums[0].assetIDs)
        state.recordAlbum(b, googleAlbumID: "B", added: ["whatsapp:2", "whatsapp:3"], members: albums[1].assetIDs)
        state.recordUpload(assetID: "8F0C/L0/001", mediaKey: "another-key", existing: false, sha1: sha("whatsapp:1"))
        #expect(WhatsAppArchive.due(albums: albums, state: state) == [["whatsapp:2"], ["whatsapp:3"]])
    }

    @Test func theSwitchIsOnForChoicesSavedBeforeItAndOffStaysOff() throws {
        let old = Data(#"{"includeNewChats":false,"choices":{"a":true}}"#.utf8)
        var state = try JSONDecoder().decode(WhatsAppState.self, from: old)
        #expect(state.archivesFiled && state.isOn("a"))
        state.archivesFiled = false
        let again = try JSONDecoder().decode(WhatsAppState.self, from: try JSONEncoder().encode(state))
        #expect(!again.archivesFiled)
    }

    @Test func aRecordWrittenBeforeArchivingStillLoads() throws {
        let old = Data(#"{"mediaKey":"k","date":0,"existing":false}"#.utf8)
        #expect(try JSONDecoder().decode(BackupRecord.self, from: old).archived == nil)
    }

    private func sha(_ id: String) -> Data { Data(repeating: UInt8(id.last!.asciiValue!), count: 20) }

    @Test func eachChatIsOneCallAndOnlyWhatGoogleConfirmedIsRecorded() async {
        var sent: [[String]] = [], recorded: [[String]] = []
        let outcome = await WhatsAppArchive.send(
            [["whatsapp:1", "whatsapp:2"], ["whatsapp:3"], ["whatsapp:4"]], excluding: [],
            sha1: { self.sha($0) },
            archive: { keys throws(GooglePhotosError) in
                sent.append(keys)
                // Google refuses one chat's call: the others go on.
                if keys.count == 1, sent.count == 2 { throw .http(status: 400, message: "no") }
            },
            confirmed: { recorded.append($0) })
        #expect(sent.count == 3)
        #expect(sent.first == ["whatsapp:1", "whatsapp:2"].map { WhatsAppArchive.dedupKey(sha1: sha($0)) })
        #expect(recorded == [["whatsapp:1", "whatsapp:2"], ["whatsapp:4"]])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 3, failed: 1))
    }

    @Test func anAccountOrNetworkFailureStopsAndLeavesTheRest() async {
        var calls = 0
        let outcome = await WhatsAppArchive.send(
            [["whatsapp:1"], ["whatsapp:2", "whatsapp:3"]], excluding: [], sha1: { self.sha($0) },
            archive: { _ throws(GooglePhotosError) in
                calls += 1
                throw .rateLimited
            },
            confirmed: { _ in Issue.record("nothing was confirmed") })
        #expect(calls == 1)
        #expect(outcome == WhatsAppArchive.Outcome(archived: 0, failed: 3))
    }

    /// A Photos item of this run that has no record yet, and a file that is
    /// gone or changed: neither is sent.
    @Test func whatPhotosIsSendingThisRunAndWhatCannotBeReadAreLeftAlone() async {
        var sent: [String] = []
        let outcome = await WhatsAppArchive.send(
            [["whatsapp:1", "whatsapp:2", "whatsapp:3"]], excluding: [sha("whatsapp:1")],
            sha1: { $0 == "whatsapp:2" ? nil : self.sha($0) },
            archive: { keys throws(GooglePhotosError) in sent += keys },
            confirmed: { _ in })
        #expect(sent == [WhatsAppArchive.dedupKey(sha1: sha("whatsapp:3"))])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 1, failed: 1))
    }

    @Test func aLargeChatGoesInCallsOfFiveHundred() async {
        var sizes: [Int] = []
        let many = (0..<1_100).map { "whatsapp:\($0)" }
        let outcome = await WhatsAppArchive.send(
            [many], excluding: [], sha1: { _ in Data(count: 20) },
            archive: { keys throws(GooglePhotosError) in sizes.append(keys.count) }, confirmed: { _ in })
        #expect(sizes == [500, 500, 100])
        #expect(outcome.archived == 1_100)
    }
}
