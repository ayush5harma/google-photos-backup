import Foundation
import Testing
@testable import PhotosBackupCore

/// The copy the Mac sends: the bridge takes a file's modified time as the
/// photo's date, so the copy is dated and the folder is left as it was.
@Suite struct WhatsAppStagedCopyTests {
    private let fixture: WhatsAppFixture
    private let staging: URL

    init() throws {
        fixture = try WhatsAppFixture()
        staging = fixture.root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    }

    private func items(_ date: Double? = 700_000_000) throws -> [WhatsAppMediaItem] {
        let chat = try fixture.chat("Chat A", jid: "a@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/a/1.jpg", date: date)
        try fixture.file("Media/a/1.jpg", "one")
        return try fixture.scan().items
    }

    private func modified(_ url: URL) throws -> Date {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }

    @Test func theCopyIsDatedByItsMessageAndTheFolderIsLeftAlone() throws {
        let item = try #require(try items().first)
        let before = try fixture.contents()
        let wasModified = try modified(item.url)
        let copy = try item.stagedCopy(in: staging)
        #expect(abs(try modified(copy).timeIntervalSince(Date(timeIntervalSinceReferenceDate: 700_000_000))) < 1)
        #expect(try Data(contentsOf: copy) == Data("one".utf8))
        #expect(try modified(item.url) == wasModified)
        #expect(try fixture.contents() == before)
    }

    @Test func aMessageWithoutADateLeavesTheFilesOwnTime() throws {
        let file = fixture.data.appendingPathComponent("Message/Media/a/1.jpg")
        let chat = try fixture.chat("Chat A", jid: "a@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/a/1.jpg", date: nil)
        try fixture.file("Media/a/1.jpg", "one")
        let own = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes([.modificationDate: own], ofItemAtPath: file.path)
        let item = try #require(try fixture.scan().items.first)
        #expect(abs(try modified(item.stagedCopy(in: staging)).timeIntervalSince(own)) < 1)
    }

    /// An unplugged drive takes every file with it: that is one folder gone,
    /// not each file removed by WhatsApp.
    @Test func aFolderThatWentAwayIsNotReportedAsItsFiles() throws {
        let item = try #require(try items().first)
        try FileManager.default.removeItem(at: item.url)
        #expect(throws: WhatsAppCopyError.gone) { try item.stagedCopy(in: staging, from: fixture.data) }
        try FileManager.default.removeItem(at: fixture.data)
        #expect(throws: WhatsAppCopyError.folderGone) { try item.stagedCopy(in: staging, from: fixture.data) }
    }

    @Test func otherBytesAreNeverSentUnderTheItem() throws {
        let item = try #require(try items().first)
        try fixture.file("Media/a/1.jpg", "two")
        #expect(throws: WhatsAppCopyError.changed) { try item.stagedCopy(in: staging) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
    }

    @Test func aFileWhatsAppRemovedIsGone() throws {
        let item = try #require(try items().first)
        try FileManager.default.removeItem(at: item.url)
        #expect(throws: WhatsAppCopyError.gone) { try item.stagedCopy(in: staging) }
    }

    @Test func aFileThatBecameALinkIsNotFollowed() throws {
        let item = try #require(try items().first)
        let outside = fixture.root.appendingPathComponent("outside.jpg")
        try Data("one".utf8).write(to: outside)
        try FileManager.default.removeItem(at: item.url)
        try FileManager.default.createSymbolicLink(at: item.url, withDestinationURL: outside)
        let wasModified = try modified(outside)
        #expect(throws: WhatsAppCopyError.changed) { try item.stagedCopy(in: staging) }
        #expect(try modified(outside) == wasModified)
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
    }

    @Test func twoFilesOfOneNameDoNotCollideAndNoChatIsInTheStagedPath() throws {
        let first = try fixture.chat("Chat A", jid: "a@s.whatsapp.net")
        let second = try fixture.chat("Chat B", jid: "b@s.whatsapp.net")
        try fixture.media(chat: first, path: "Media/a/1.jpg")
        try fixture.media(chat: second, path: "Media/b/1.jpg")
        try fixture.file("Media/a/1.jpg", "one")
        try fixture.file("Media/b/1.jpg", "two")
        let copies = try fixture.scan().items.map { try $0.stagedCopy(in: staging) }
        #expect(Set(copies.map(\.path)).count == 2)
        #expect(copies.allSatisfy { $0.deletingLastPathComponent().path == staging.path && $0.pathExtension == "jpg" })
        #expect(copies.allSatisfy { !$0.lastPathComponent.contains("s.whatsapp.net") })
    }
}

/// A chat album asks for a create once: an unanswered create may have made
/// the album, and there is no other way to tell it from a new chat's.
@Suite struct WhatsAppAlbumTargetTests {
    @Test func aChatAlbumAsksForItsCreateOnce() throws {
        let state = BackupState()
        let chat = state.splittingAlbumTarget(for: WhatsAppBackup.albumID(for: "a"), title: "WhatsApp – Chat A")
        #expect(chat.retryCreate == false)
        #expect(chat.splitMissing == true)
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(chat)) as? [String: Any])
        #expect(json["retry_create"] as? Bool == false)

        let photos = state.splittingAlbumTarget(for: "album", title: "Holiday")
        #expect(photos.retryCreate == nil)
        let other = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(photos)) as? [String: Any])
        #expect(other["retry_create"] == nil)
    }
}
