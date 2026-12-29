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

    /// The chat sends a photo, Photos backs the same one up, the owner edits it:
    /// the Photos record now holds the edit, and the original must still stay.
    @Test func aPhotosItemEditedSinceStillKeepsTheChatCopyOfTheOriginal() throws {
        var state = filed
        state.recordUpload(assetID: "8F0C/L0/001", mediaKey: "key-whatsapp:1", existing: true)
        state.recordUpload(assetID: "8F0C/L0/001", mediaKey: "key-edit", existing: false, sha1: sha("edit9"))
        #expect(WhatsAppArchive.due(albums: albums, state: state) == [["whatsapp:2"], ["whatsapp:3"]])
        // It is kept with the record, and clearing the history keeps it too.
        let again = try JSONDecoder().decode(BackupState.self, from: try JSONEncoder().encode(state))
        #expect(again == state && again.clearingHistory().neverArchived == ["whatsapp:1"])
    }

    @Test func aPhotosRecordGoogleLostStillKeepsTheChatCopy() {
        var state = filed
        state.recordUpload(assetID: "8F0C/L0/001", mediaKey: "key-whatsapp:1", existing: false)
        state.forgetUploads(withMediaKeys: ["key-whatsapp:1"], among: ["8F0C/L0/001"], reportedBy: nil)
        #expect(WhatsAppArchive.due(albums: albums, state: state) == [["whatsapp:2"], ["whatsapp:3"]])
    }

    /// Google lost the key and the file went up again as new: it was still
    /// there before the chat first sent it.
    @Test func aForcedReUploadDoesNotMakeWhatGoogleHadBeforeDue() {
        var state = filed
        state.recordUpload(assetID: "whatsapp:1", mediaKey: "key-whatsapp:1", existing: true)
        state.forgetUploads(withMediaKeys: ["key-whatsapp:1"], among: ["whatsapp:1"], reportedBy: a)
        state.recordUpload(assetID: "whatsapp:1", mediaKey: "key-new", existing: false)
        state.recordAlbum(a, googleAlbumID: "A", added: ["whatsapp:1"])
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
}
