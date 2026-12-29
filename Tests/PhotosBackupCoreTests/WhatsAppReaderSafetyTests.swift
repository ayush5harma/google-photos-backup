import Foundation
import Testing
@testable import PhotosBackupCore

/// What the reader may leave behind, refuse, or pair wrongly.
@Suite struct WhatsAppReaderSafetyTests {
    private let jid = "15550100@s.whatsapp.net"

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func aCopyLeftByAKilledScanIsSweptByTheNext() throws {
        let fixture = try WhatsAppFixture()
        let left = fixture.scratch.appendingPathComponent("photos-backup-whatsapp-left", isDirectory: true)
        let other = fixture.scratch.appendingPathComponent("something else", isDirectory: true)
        for folder in [left, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("copy".utf8).write(to: folder.appendingPathComponent("ChatStorage.sqlite"))
        }
        _ = try fixture.scan()
        #expect(!exists(left))
        #expect(exists(other))
    }

    @Test func theSweepAtLaunchNeedsNoFolder() throws {
        let fixture = try WhatsAppFixture()
        let left = fixture.scratch.appendingPathComponent("photos-backup-whatsapp-left", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        WhatsAppMediaReader.sweep(in: fixture.scratch)
        #expect(!exists(left))
    }

    @Test func aDatabaseWithoutItsMessageFolderIsNotAFolderOfNoMedia() throws {
        let fixture = try WhatsAppFixture()
        try FileManager.default.removeItem(at: fixture.data.appendingPathComponent("Message"))
        #expect(throws: WhatsAppReadError.noData) { try fixture.scan() }
    }

    @Test func aMessageFolderThatCannotBeListedIsUnreadable() throws {
        let fixture = try WhatsAppFixture()
        let messages = fixture.data.appendingPathComponent("Message")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: messages.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: messages.path) }
        #expect(throws: WhatsAppReadError.unreadable) { try fixture.scan() }
    }

    @Test func aDatabaseThatChangesWhileCopiedIsCopiedAgain() throws {
        let fixture = try WhatsAppFixture()
        let database = fixture.root.appendingPathComponent("db")
        let log = fixture.root.appendingPathComponent("db-wal")
        try Data("one".utf8).write(to: database)

        var copies = 0
        try WhatsAppMediaReader.copyUnchanged([database, log]) {
            copies += 1
            // A log that appears during the first copy does not belong to the
            // database already copied.
            if copies == 1 { try Data("two".utf8).write(to: log) }
        }
        #expect(copies == 2)

        copies = 0
        #expect(throws: WhatsAppReadError.snapshotFailed) {
            try WhatsAppMediaReader.copyUnchanged([database, log]) {
                copies += 1
                try Data(repeating: 0, count: copies).write(to: database)
            }
        }
        #expect(copies == 3)
    }

    @Test func aChatIsLeftOutOnlyWhenEverySessionOfItsAddressIs() throws {
        let fixture = try WhatsAppFixture()
        // The hidden session comes first, as an old one would.
        let hidden = try fixture.chat("Old name", jid: jid, hidden: true)
        let removed = try fixture.chat("Older name", jid: jid, removed: true)
        let live = try fixture.chat("Chat A", jid: jid)
        for (chat, path) in [(hidden, "Media/a/h.jpg"), (removed, "Media/a/r.jpg"), (live, "Media/a/l.jpg")] {
            try fixture.media(chat: chat, path: path)
            try fixture.file(path, path)
        }
        let report = try fixture.scan()

        #expect(report.leftOutChats == 0)
        #expect(report.listedChats.map(\.name) == ["Chat A"])
        #expect(report.listedChats.map(\.photos) == [1])
        #expect(report.items.map(\.url.lastPathComponent) == ["l.jpg"])
    }

    /// copyUnchanged where the reader uses it: a message that arrives between
    /// the copy of the database and of its log is in what is read.
    @Test func aDatabaseThatChangesWhileItIsCopiedIsCopiedAgain() throws {
        final class Arrival: @unchecked Sendable {
            let fixture: WhatsAppFixture
            var chat = 0
            var rounds = 0
            init() throws { fixture = try WhatsAppFixture(wal: true) }
        }
        let arrival = try Arrival()
        let fixture = arrival.fixture
        arrival.chat = try fixture.chat("Chat A", jid: "911111111111@s.whatsapp.net")
        for index in 1...2 { try fixture.file("Media/a/\(index).jpg", "a\(index)") }
        try fixture.media(chat: arrival.chat, path: "Media/a/1.jpg")

        var reader = WhatsAppMediaReader(picked: fixture.data, temporaryDirectory: fixture.scratch)
        reader.copyFile = { from, to in
            try FileManager.default.copyItem(at: from, to: to)
            guard to.path.hasSuffix("-wal") else { return }
            arrival.rounds += 1
            // After the log was copied: only another round can carry it.
            if arrival.rounds == 1 { try arrival.fixture.media(chat: arrival.chat, path: "Media/a/2.jpg") }
        }
        let report = try reader.scan()

        #expect(arrival.rounds == 2)
        #expect(report.items.count == 2)
    }
}
