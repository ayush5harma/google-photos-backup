import Foundation
@testable import PhotosBackupCore
import Testing

/// What both apps offer "Add Them" and "Skip" for: each account's held
/// photos, album by album.
@Suite struct HeldAlbumNoticeTests {
    private static let first = "first@example.com"
    private static let second = "second@example.com"

    private static func ids(_ prefix: String, _ count: Int) -> [String] { (0..<count).map { "\(prefix)\($0)" } }

    private let album = AlbumSnapshot(id: "shared", title: "Shared", kind: .user, assetIDs: ids("new", 30) + ids("old", 3))

    private var accounts: [BackupAccount] {
        var library = AccountLibrary()
        _ = library.adopting(account: Self.first)
        _ = library.adopting(account: Self.second)
        return library.accounts
    }

    /// A record whose "shared" album was linked holding the old photos only.
    private func linked(selected: Set<String> = []) -> BackupState {
        var state = BackupState()
        state.selectedAlbumIDs = selected
        state.mirrors["shared"] = AlbumMirror(googleAlbumID: "google-shared", addedAssetIDs: Set(Self.ids("old", 3)))
        return state
    }

    @Test func eachAccountsHeldPhotosAreTheirOwnNotice() {
        let records = [Self.first: linked(), Self.second: linked()]
        let notices = BackupPlanner.heldAlbumNotices(albums: [album], accounts: accounts, selection: ["shared"],
                                                     mirrorAlbums: true) { records[$0] }
        #expect(notices.map(\.account) == [Self.first, Self.second])
        #expect(notices.map(\.accountTitle) == [Self.first, Self.second])
        #expect(notices.map(\.count) == [30, 30])
        #expect(notices.map(\.held.title) == ["Shared", "Shared"])
        #expect(Set(notices.map(\.id)).count == 2, "one row each, though both are about the same album")
    }

    /// The selection is shared (accounts.json); a record's own copy of it may
    /// be stale, above all an added account's.
    @Test func theSharedSelectionDecidesWhatIsShown() {
        let stale = linked(selected: ["shared"])
        #expect(BackupPlanner.heldAlbumNotices(albums: [album], accounts: accounts, selection: [],
                                               mirrorAlbums: true) { _ in stale }.isEmpty)
        #expect(BackupPlanner.heldAlbumNotices(albums: [album], accounts: accounts, selection: ["shared"],
                                               mirrorAlbums: true) { _ in linked() }.count == 2)
    }

    @Test func nothingIsHeldWhileAlbumsAreNotMirrored() {
        #expect(BackupPlanner.heldAlbumNotices(albums: [album], accounts: accounts, selection: ["shared"],
                                               mirrorAlbums: false) { _ in linked() }.isEmpty)
    }

    @Test func oneAccountNeedsNoName() {
        let notices = BackupPlanner.heldAlbumNotices(albums: [album], accounts: Array(accounts.prefix(1)), selection: ["shared"],
                                                     mirrorAlbums: true) { _ in linked() }
        #expect(notices.map(\.accountTitle) == [nil])
    }

    @Test func anAccountWithoutARecordHasNoNotice() {
        let notices = BackupPlanner.heldAlbumNotices(albums: [album], accounts: accounts, selection: ["shared"],
                                                     mirrorAlbums: true) { $0 == Self.second ? linked() : nil }
        #expect(notices.map(\.account) == [Self.second])
    }
}
