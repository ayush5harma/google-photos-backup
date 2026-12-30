import CryptoKit
import Foundation
import Testing
@testable import PhotosBackupCore

/// Two one-to-one conversations and helpers over the synthetic chat.db.
private final class ChatsFixture {
    let library: MessagesArchiveFixture
    private var nextMessage: Int64 = 0
    private var nextAttachment: Int64 = 0

    static let personA = "+15550100"
    static let personB = "person@example.com"
    static let keyA = AccountLibrary.reference(for: personA)
    static let keyB = AccountLibrary.reference(for: personB)

    init() throws {
        library = try MessagesArchiveFixture()
        try library.addHandle(1, Self.personA)
        try library.addHandle(2, Self.personB)
        try library.addChat(1, guid: "iMessage;-;a", identifier: Self.personA, handles: [1])
        try library.addChat(2, guid: "iMessage;-;b", identifier: Self.personB, handles: [2])
    }

    deinit { library.remove() }

    /// One message with one attachment. `bytes` nil leaves no file on disk.
    func media(chat: Int64 = 1, _ relative: String, bytes: String? = "pixels", minute: Int = 0, path: String?? = .none,
               name: String? = nil, sticker: Bool = false, hidden: Bool = false) throws {
        var stored: String? = "~/Library/Messages/Attachments/\(relative)"
        if let bytes { try library.writeAttachment(relative, bytes: bytes) }
        if case let .some(other) = path { stored = other }
        nextMessage += 1
        nextAttachment += 1
        try library.add(.init(rowID: nextMessage, chat: chat, text: "never read", date: MessagesArchiveFixture.time(minute)))
        try library.addAttachment(nextAttachment, message: nextMessage, filename: stored,
                                  name: name ?? (relative as NSString).lastPathComponent, sticker: sticker, hidden: hidden)
    }

    var configuration: MessagesChatReader.Configuration {
        .init(database: library.database, attachmentsRoot: library.attachments, homeDirectory: library.home,
              temporaryDirectory: library.temporary)
    }

    func scan(_ wanted: Set<String> = [], known: [WhatsAppFileStamp: String] = [:],
              names: HandleNames = HandleNames()) throws -> MessagesChatReport {
        var configuration = configuration
        configuration.known = known
        configuration.names = names
        return try MessagesChatReader(configuration: configuration, wants: { wanted.contains($0) }).scan()
    }

    func file(_ relative: String) -> URL { library.attachments.appendingPathComponent(relative) }
}

private final class Stamps: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [[WhatsAppFileStamp: String]] = []
    func add(_ some: [WhatsAppFileStamp: String]) { lock.withLock { all.append(some) } }
    var saved: [[WhatsAppFileStamp: String]] { lock.withLock { all } }
}

@Suite struct MessagesChatReaderTests {
    private let both: Set<String> = [ChatsFixture.keyA, ChatsFixture.keyB]

    private func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @Test func albumIDsAndItemIDsAreRecognised() {
        let id = MessagesChatBackup.albumID(for: "abc")
        #expect(id == "messages-chat:abc")
        #expect(MessagesChatBackup.isChatAlbum(id))
        #expect(MessagesChatBackup.chatKey(of: id) == "abc")
        #expect(MessagesChatBackup.chatKey(of: "whatsapp-chat:abc") == nil)
        #expect(MessagesChatBackup.isItem("messages:00"))
        #expect(!MessagesChatBackup.isItem("messages-chat:00"))
    }

    @Test func readsAWantedConversation() throws {
        let fixture = try ChatsFixture()
        try fixture.media("a/one.jpg", bytes: "one", minute: 2)
        try fixture.media("a/two.MOV", bytes: "two", minute: 1)

        let report = try fixture.scan([ChatsFixture.keyA])
        #expect(report.items.map(\.id) == ["messages:\(hash("one"))", "messages:\(hash("two"))"])
        #expect(report.items.map(\.kind) == [.photo, .video])
        #expect(report.items.map(\.filename) == ["Messages-\(hash("one").prefix(12)).jpg", "Messages-\(hash("two").prefix(12)).mov"])
        #expect(report.items[0].contentHash == hash("one"))
        #expect(report.items[0].bytes == 3)
        #expect(report.items[0].date == Date(timeIntervalSinceReferenceDate: 813_661_320))
        let chat = try #require(report.chats.first)
        #expect(chat.key == ChatsFixture.keyA)
        #expect(chat.name == ChatsFixture.personA)
        #expect(chat.albumTitle == "\(ChatsFixture.personA) – iMessage")
        #expect((chat.photos, chat.videos, chat.isGroup) == (1, 1, false))
        #expect(chat.latest == Date(timeIntervalSinceReferenceDate: 813_661_320))
        #expect(report.hashed == 2)
        #expect(report.covered == [ChatsFixture.keyA])
        #expect(report.item(report.items[1].id) == report.items[1])
        #expect(report.item("messages:none") == nil)
        let albums = report.albums(on: both)
        #expect(albums == [AlbumSnapshot(id: "messages-chat:\(ChatsFixture.keyA)", title: chat.albumTitle, kind: .user,
                                         assetIDs: [report.items[0].id, report.items[1].id])])
        #expect(report.albums(on: []).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.library.temporary.path).isEmpty)
    }

    @Test func givesTheSameIDAndNameAsTheMessagesScanner() throws {
        let fixture = try ChatsFixture()
        try fixture.media("a/one.JPG", bytes: "one")
        try fixture.media("a/copy.jpeg", bytes: "one")
        try fixture.media("a/two.mp4", bytes: "two")

        let report = try fixture.scan(both)
        let scanned = try MessagesMediaScanner(configuration: .init(
            attachmentsRoot: fixture.library.attachments, database: fixture.library.database,
            homeDirectory: fixture.library.home, temporaryDirectory: fixture.library.temporary)).scan()
        #expect(report.items.map(\.id) == scanned.items.map(\.id))
        #expect(report.items.map(\.filename) == scanned.items.map(\.filename))
    }

    @Test func countsWhatItSkipsByReason() throws {
        let fixture = try ChatsFixture()
        try fixture.media("a/real.jpg")
        try fixture.media("a/gone.jpg", bytes: nil)
        try fixture.media("a/never.jpg", bytes: nil, path: .some(nil))
        try fixture.media("a/blank.jpg", bytes: nil, path: .some(""))
        try fixture.media("a/empty.jpg", bytes: "")
        try FileManager.default.createDirectory(at: fixture.file("a/folder.jpg"), withIntermediateDirectories: true)
        try fixture.media("a/folder.jpg", bytes: nil)
        try fixture.media("a/sticker.png", sticker: true)
        try fixture.media("a/preview.jpg", hidden: true)
        try fixture.media("a/paper.pdf")
        try fixture.media("a/voice.caf")

        let report = try fixture.scan([ChatsFixture.keyA])
        let expected = MessagesChatSkips(notOnThisMac: 5, sticker: 1, hidden: 1, otherType: 2)
        #expect(report.skipped == expected)
        #expect(report.chats.map(\.skipped) == [expected])
        #expect(report.items.count == 1)
    }

    @Test func listsOnlyConversationsWithAPhotoOrVideo() throws {
        let fixture = try ChatsFixture()
        try fixture.media(chat: 1, "a/gone.jpg", bytes: nil)
        try fixture.media(chat: 2, "b/paper.pdf")
        try fixture.media(chat: 2, "b/sticker.png", sticker: true)

        let report = try fixture.scan(both)
        #expect(report.chats.map(\.key) == [ChatsFixture.keyA])
        #expect(report.covered == [ChatsFixture.keyA])
        #expect(report.skipped == MessagesChatSkips(notOnThisMac: 1, sticker: 1, otherType: 1))
        #expect(report.albums(on: both).isEmpty)
    }

    @Test func judgesTheTypeByTheTransferNameWhenThereIsNoPath() throws {
        let fixture = try ChatsFixture()
        try fixture.media("a/x", bytes: nil, path: .some(nil), name: "IMG_0001.HEIC")
        let report = try fixture.scan()
        #expect(report.chats.map(\.skipped.notOnThisMac) == [1])
    }

    @Test func refusesPathsThatLeaveTheFolder() throws {
        let fixture = try ChatsFixture()
        let outside = fixture.library.root.appendingPathComponent("outside.jpg")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: fixture.file("link.jpg"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: fixture.file("folder"), withDestinationURL: fixture.library.root)
        try fixture.media("link.jpg", bytes: nil)
        try fixture.media("folder/outside.jpg", bytes: nil)
        try fixture.media("x.jpg", bytes: nil, path: .some("~/Library/Messages/Attachments/../../../../outside.jpg"))
        try fixture.media("y.jpg", bytes: nil, path: .some(outside.path))

        let report = try fixture.scan(both)
        #expect(report.items.isEmpty)
        #expect(report.hashed == 0)
        #expect(report.skipped == MessagesChatSkips(outsideFolder: 4))
    }

    @Test func neverOpensTheFilesOfAnOffConversation() throws {
        let fixture = try ChatsFixture()
        try fixture.media("a/locked.jpg")
        try fixture.media("a/locked.jpg", bytes: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: fixture.file("a/locked.jpg").path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.file("a/locked.jpg").path) }

        let off = try fixture.scan()
        #expect(off.chats.map(\.photos) == [1])
        #expect(off.chats.map(\.skipped) == [MessagesChatSkips()])
        #expect(off.hashed == 0)
        #expect(off.items.isEmpty)
        #expect(off.covered.isEmpty)

        let on = try fixture.scan([ChatsFixture.keyA])
        #expect(on.skipped == MessagesChatSkips(unreadable: 2))
        #expect(on.chats.map(\.photos) == [0])
        #expect(on.items.isEmpty)
    }

    @Test func theSameBytesAreOneItemWithEveryChatAndTheEarliestDate() throws {
        let fixture = try ChatsFixture()
        try fixture.media(chat: 1, "a/later.jpg", bytes: "same", minute: 5)
        try fixture.media(chat: 1, "a/again.jpg", bytes: "same", minute: 9)
        try fixture.media(chat: 2, "b/earlier.jpg", bytes: "same", minute: 1)

        let report = try fixture.scan(both)
        #expect(report.items.count == 1)
        #expect(report.items[0].chatKeys == both)
        #expect(report.items[0].date == Date(timeIntervalSinceReferenceDate: 813_661_260))
        #expect(report.chats.map(\.photos) == [1, 1])
        // Newest media message first.
        #expect(report.chats.map(\.key) == [ChatsFixture.keyA, ChatsFixture.keyB])
        #expect(report.albums(on: both).map(\.assetIDs) == [[report.items[0].id], [report.items[0].id]])

        // Off, the two files of the first count as two.
        #expect(try fixture.scan().chats.map(\.photos) == [2, 1])
    }

    @Test func aSecondScanHashesNothing() throws {
        let fixture = try ChatsFixture()
        try fixture.media("a/one.jpg", bytes: "one")
        let first = try fixture.scan([ChatsFixture.keyA])
        let second = try fixture.scan([ChatsFixture.keyA], known: first.known)
        #expect(second.hashed == 0)
        #expect(second.items == first.items)
        #expect(second.known == first.known)
        // Carried through a scan with the conversation off.
        #expect(try fixture.scan(known: first.known).known == first.known)

        try Data("changed".utf8).write(to: fixture.file("a/one.jpg"))
        let third = try fixture.scan([ChatsFixture.keyA], known: first.known)
        #expect(third.hashed == 1)
        #expect(third.items.map(\.id) == ["messages:\(hash("changed"))"])
    }

    @Test func twoRowsForOneIdentifierAreOneConversation() throws {
        let fixture = try ChatsFixture()
        try fixture.library.addHandle(3, ChatsFixture.personA)
        try fixture.library.addChat(3, guid: "SMS;-;a", identifier: ChatsFixture.personA, service: "SMS", handles: [3])
        try fixture.media(chat: 1, "a/one.jpg", bytes: "one")
        try fixture.media(chat: 3, "a/two.jpg", bytes: "two")

        let names = HandleNames([.init(name: "Person A", handles: [ChatsFixture.personA])])
        let report = try fixture.scan([ChatsFixture.keyA], names: names)
        #expect(report.chats.map(\.name) == ["Person A"])
        #expect(report.chats.map(\.photos) == [2])
        #expect(report.albums(on: both).count == 1)
    }

    @Test func namesAGroupByItsDisplayNameOrItsPeople() throws {
        let fixture = try ChatsFixture()
        try fixture.library.addChat(3, guid: "iMessage;+;g", identifier: "chat100", name: " Trip \n group ", group: true, handles: [1, 2])
        try fixture.library.addChat(4, guid: "iMessage;+;h", identifier: "chat200", group: true, handles: [1, 2])
        try fixture.media(chat: 3, "g/one.jpg", minute: 2)
        try fixture.media(chat: 4, "h/one.jpg", minute: 1)

        let report = try fixture.scan()
        #expect(report.chats.map(\.name) == ["Trip group", "\(ChatsFixture.personA) & \(ChatsFixture.personB)"])
        #expect(report.chats.map(\.isGroup) == [true, true])
    }

    @Test func opensADatabaseThatLacksTheNewerColumns() throws {
        let fixture = try ChatsFixture()
        try fixture.media("a/one.jpg")
        for column in ["is_sticker", "hide_attachment", "transfer_name"] {
            try fixture.library.sql("ALTER TABLE attachment DROP COLUMN \(column)")
        }
        try fixture.library.sql("ALTER TABLE chat DROP COLUMN display_name")
        try fixture.library.sql("ALTER TABLE chat DROP COLUMN style")
        #expect(try fixture.scan([ChatsFixture.keyA]).items.count == 1)
    }

    @Test func saysWhyTheDatabaseCouldNotBeRead() throws {
        let fixture = try ChatsFixture()
        let database = fixture.library.database.path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: database)
        #expect(throws: MessagesChatReadError.needsFullDiskAccess) { try fixture.scan() }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: database)
        try fixture.library.sql("DROP TABLE message_attachment_join")
        #expect(throws: MessagesChatReadError.databaseUnreadable) { try fixture.scan() }
        try Data("not a database, and long enough to have a bad header".utf8).write(to: fixture.library.database)
        #expect(throws: MessagesChatReadError.snapshotFailed) { try fixture.scan() }
        try FileManager.default.removeItem(atPath: database)
        #expect(throws: MessagesChatReadError.databaseMissing) { try fixture.scan() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.library.temporary.path).isEmpty)
    }

    @Test func theSnapshotIsGoneBeforeAFileIsHashed() throws {
        let fixture = try ChatsFixture()
        try fixture.media("a/one.jpg")
        let temporary = fixture.library.temporary.path
        let left = Stamps()
        _ = try MessagesChatReader(configuration: fixture.configuration, wants: { _ in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: temporary)) ?? ["?"]
            if !names.isEmpty { left.add([:]) }
            return true
        }).scan()
        #expect(left.saved.isEmpty)
    }

    @Test func checkpointsTheHashesAsItGoes() throws {
        let fixture = try ChatsFixture()
        try fixture.media("a/one.jpg", bytes: "one")
        try fixture.media("a/two.jpg", bytes: "two")
        let stamps = Stamps()
        _ = try MessagesChatReader(configuration: fixture.configuration, wants: { _ in true },
                                   checkpoint: { stamps.add($0) }, checkpointSeconds: 0).scan()
        #expect(stamps.saved.map(\.count) == [1, 2])
    }

    @Test func aCancelledReadStopsAndKeepsNoCopy() async throws {
        let fixture = try ChatsFixture()
        try fixture.media("a/one.jpg")
        let configuration = fixture.configuration
        let stopped = await Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try MessagesChatReader(configuration: configuration, wants: { _ in true }).scan()
                return false
            } catch {
                return error is CancellationError
            }
        }.value
        #expect(stopped)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.library.temporary.path).isEmpty)
    }

    @Test func standardPointsAtTheLibraryUnderTheHomeFolder() {
        let home = URL(fileURLWithPath: "/nowhere", isDirectory: true)
        let configuration = MessagesChatReader.Configuration.standard(home: home)
        #expect(configuration.database.path == "/nowhere/Library/Messages/chat.db")
        #expect(configuration.attachmentsRoot.path == "/nowhere/Library/Messages/Attachments")
        #expect(configuration.homeDirectory == home)
    }
}
