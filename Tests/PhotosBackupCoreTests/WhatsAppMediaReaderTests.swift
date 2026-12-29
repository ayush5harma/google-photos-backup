import CryptoKit
import Foundation
import Testing
@testable import PhotosBackupCore

@Suite struct WhatsAppMediaReaderTests {
    private func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @Test func readsTheFolderItselfAndItsParent() throws {
        for name in ["group.net.whatsapp.WhatsApp.shared", "group.net.whatsapp.WhatsAppSMB.shared"] {
            let fixture = try WhatsAppFixture(folderName: name)
            let chat = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
            try fixture.media(chat: chat, path: "Media/a/1/2/one.jpg")
            try fixture.file("Media/a/1/2/one.jpg", "one")

            for picked in [fixture.data, fixture.parent] {
                let report = try fixture.scan(picked: picked)
                #expect(report.items.map(\.id) == ["whatsapp:\(hash("one"))"])
                #expect(report.items.first?.contentHash == hash("one"))
                #expect(try Data(contentsOf: #require(report.items.first?.url)) == Data("one".utf8))
                #expect(report.chats.map(\.name) == ["Chat A"])
                #expect(report.chats.first?.photos == 1)
            }
        }
    }

    @Test func aCancelledReadStopsRatherThanFinishing() async throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/a/1/2/one.jpg")
        try fixture.file("Media/a/1/2/one.jpg", "one")
        let picked = fixture.data, scratch = fixture.scratch

        let stopped = await Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try WhatsAppMediaReader(picked: picked, temporaryDirectory: scratch).scan()
                return false
            } catch {
                return error is CancellationError
            }
        }.value
        #expect(stopped)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }

    @Test func aFolderWithoutTheDatabaseSaysSo() throws {
        let fixture = try WhatsAppFixture()
        fixture.close()
        try FileManager.default.removeItem(at: fixture.data.appendingPathComponent("ChatStorage.sqlite"))
        for picked in [fixture.data, fixture.parent, fixture.scratch] {
            #expect(throws: WhatsAppReadError.noData) { try fixture.scan(picked: picked) }
        }
    }

    @Test func aFolderThatCannotBeListedIsUnreadable() throws {
        let fixture = try WhatsAppFixture()
        #expect(throws: WhatsAppReadError.unreadable) {
            try fixture.scan(picked: fixture.root.appendingPathComponent("not there", isDirectory: true))
        }
    }

    @Test func aDatabaseThatIsNotWhatsAppsIsSaidToBeUnreadable() throws {
        let fixture = try WhatsAppFixture()
        try fixture.sql("DROP TABLE ZWAMEDIAITEM")
        #expect(throws: WhatsAppReadError.databaseUnreadable) { try fixture.scan() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.scratch.path).isEmpty)
    }

    @Test func countsWhatItSkipsByReason() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        // No local path, and a path whose file was never downloaded or is empty.
        try fixture.media(chat: chat, path: nil)
        try fixture.media(chat: chat, path: "")
        try fixture.media(chat: chat, path: "Media/a/gone.jpg")
        try fixture.media(chat: chat, path: "Media/a/empty.jpg")
        try fixture.file("Media/a/empty.jpg", "")
        // A sticker is left out even with a picture's extension.
        try fixture.media(chat: chat, path: "Media/a/sticker.webp", type: 15)
        try fixture.file("Media/a/sticker.webp", "sticker")
        try fixture.media(chat: chat, path: "Media/a/voice.opus", type: 3)
        try fixture.file("Media/a/voice.opus", "voice")
        try fixture.media(chat: chat, path: "Media/a/paper.pdf", type: 8)
        try fixture.file("Media/a/paper.pdf", "paper")

        let report = try fixture.scan()
        #expect(report.items.isEmpty)
        let expected = WhatsAppSkips(noLocalFile: 4, sticker: 1, otherType: 2)
        #expect(report.skipped == expected)
        #expect(report.chats.map(\.skipped) == [expected])
        #expect(report.chats.first?.photos == 0)
    }

    @Test func keepsGIFsAsVideosAndPhotosSentAsDocuments() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/a/gif.mp4", type: 11)
        try fixture.media(chat: chat, path: "Media/a/film.MOV", type: 2)
        try fixture.media(chat: chat, path: "Media/a/sent.JPG", type: 8)
        for name in ["gif.mp4", "film.MOV", "sent.JPG"] { try fixture.file("Media/a/\(name)", name) }

        let report = try fixture.scan()
        #expect(report.items.map(\.kind) == [.video, .video, .photo])
        #expect(report.chats.first?.videos == 2)
        #expect(report.chats.first?.photos == 1)
    }

    @Test func refusesPathsThatLeaveTheFolder() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        let outside = fixture.parent.appendingPathComponent("outside.jpg")
        try Data("outside".utf8).write(to: outside)
        let media = fixture.data.appendingPathComponent("Message/Media")
        try FileManager.default.createSymbolicLink(at: media.appendingPathComponent("link.jpg"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: media.appendingPathComponent("folder"), withDestinationURL: fixture.parent)
        try fixture.media(chat: chat, path: "../../outside.jpg")
        try fixture.media(chat: chat, path: "Media/link.jpg")
        try fixture.media(chat: chat, path: "Media/folder/outside.jpg")

        let report = try fixture.scan()
        #expect(report.items.isEmpty)
        #expect(report.skipped == WhatsAppSkips(outsideFolder: 3))
    }

    @Test func refusesADatabaseThatLinksOutOfTheFolder() throws {
        let fixture = try WhatsAppFixture()
        fixture.close()
        let database = fixture.data.appendingPathComponent("ChatStorage.sqlite")
        let elsewhere = fixture.root.appendingPathComponent("elsewhere.sqlite")
        try FileManager.default.moveItem(at: database, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: database, withDestinationURL: elsewhere)
        #expect(throws: WhatsAppReadError.noData) { try fixture.scan() }
    }

    @Test func theSameBytesInTwoChatsAreOneItemInBoth() throws {
        let fixture = try WhatsAppFixture()
        let first = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        let second = try fixture.chat("Chat B", jid: "15550101@s.whatsapp.net")
        try fixture.media(chat: first, path: "Media/a/later.jpg", date: 700_000_100)
        try fixture.media(chat: second, path: "Media/b/earlier.jpg", date: 700_000_000)
        try fixture.media(chat: second, path: "Media/b/earlier.jpg", date: 700_000_200)
        try fixture.file("Media/a/later.jpg", "same")
        try fixture.file("Media/b/earlier.jpg", "same")

        let report = try fixture.scan()
        #expect(report.items.count == 1)
        #expect(report.items[0].chatKeys == Set(report.chats.map(\.key)))
        #expect(report.chats.count == 2)
        #expect(report.chats.map(\.photos) == [1, 1])
        // The first time it was seen, whichever row came first.
        #expect(report.items[0].date == Date(timeIntervalSinceReferenceDate: 700_000_000))
    }

    @Test func theChatComesFromTheDatabaseNotTheFolderName() throws {
        let fixture = try WhatsAppFixture()
        _ = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        let second = try fixture.chat("Chat B", jid: "15550101@s.whatsapp.net")
        try fixture.media(chat: second, path: "Media/15550100@s.whatsapp.net/1/2/one.jpg")
        try fixture.file("Media/15550100@s.whatsapp.net/1/2/one.jpg", "one")

        let report = try fixture.scan()
        #expect(report.chats.map(\.name) == ["Chat B"])
        #expect(report.items.first?.chatKeys == [AccountLibrary.reference(for: "15550101@s.whatsapp.net")])
    }

    @Test func keysAreHashesAndNothingKeptCarriesTheNumber() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat(nil, jid: "15550100@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/15550100@s.whatsapp.net/one.jpg")
        try fixture.file("Media/15550100@s.whatsapp.net/one.jpg", "one")

        let report = try fixture.scan()
        let key = AccountLibrary.reference(for: "15550100@s.whatsapp.net")
        #expect(report.chats.map(\.key) == [key])
        #expect(report.chats.first?.name == nil)
        #expect(report.chats.first?.albumTitle == "WhatsApp – Chat \(key.prefix(6))")
        let kept = String(decoding: try JSONEncoder().encode(report.known), as: UTF8.self)
        #expect(!kept.contains("15550100"))
    }

    @Test func messageDatesCountFrom2001() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/a/one.jpg", date: 86_400.5)
        try fixture.file("Media/a/one.jpg", "one")
        // 2001-01-02 00:00:00.5 UTC.
        #expect(try fixture.scan().items.first?.date == Date(timeIntervalSince1970: 978_393_600.5))
    }

    @Test func aFileAlreadyKnownIsNotHashedAgain() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/a/one.jpg")
        let file = try fixture.file("Media/a/one.jpg", "one")

        let first = try fixture.scan()
        #expect(first.hashed == 1)
        // A made-up hash proves the known one is taken rather than recomputed.
        let known = first.known.mapValues { _ in "remembered" }
        let second = try fixture.scan(known: known)
        #expect(second.hashed == 0)
        #expect(second.items.map(\.id) == ["whatsapp:remembered"])
        #expect(second.known == known)

        try Data("changed".utf8).write(to: file)
        let third = try fixture.scan(known: known)
        #expect(third.hashed == 1)
        #expect(third.items.map(\.id) == ["whatsapp:\(hash("changed"))"])
        #expect(third.known.count == 1)
    }

    @Test func aFileDownloadedLaterIsFoundOnTheNextRead() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/a/late.jpg")
        let first = try fixture.scan()
        #expect(first.items.isEmpty)
        try fixture.file("Media/a/late.jpg", "late")
        #expect(try fixture.scan(known: first.known).items.count == 1)
    }

    @Test func theSourceIsUntouchedAndTheCopyIsRemoved() throws {
        let fixture = try WhatsAppFixture(wal: true)
        let chat = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/a/one.jpg")
        try fixture.file("Media/a/one.jpg", "one")
        // A writer still holds the database: the rows are only in -wal.
        #expect(FileManager.default.fileExists(atPath: fixture.data.appendingPathComponent("ChatStorage.sqlite-wal").path))
        let before = try fixture.contents()

        #expect(try fixture.scan().items.count == 1)
        #expect(try fixture.contents() == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.scratch.path).isEmpty)
    }

    @Test func readingACleanlyClosedWALDatabaseCreatesNoSidecar() throws {
        let fixture = try WhatsAppFixture(wal: true)
        let chat = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/a/one.jpg")
        try fixture.file("Media/a/one.jpg", "one")
        fixture.close()
        // Apple's SQLite may leave the files behind; the case here is without.
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(at: fixture.data.appendingPathComponent("ChatStorage.sqlite\(suffix)"))
        }
        let before = try fixture.contents()

        #expect(try fixture.scan().items.count == 1)
        #expect(try fixture.contents() == before)
    }
}
