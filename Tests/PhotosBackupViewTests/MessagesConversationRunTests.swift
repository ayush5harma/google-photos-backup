import CryptoKit
import Foundation
@testable import PhotosBackup
import PhotosBackupCore
import XCTest

/// A Messages conversation through the real app model, engine and bridge,
/// against the fake gpmc: its photos go up dated by their messages, into the
/// conversation's album, and leave the main view once the album holds them.
///
/// Runs only from scripts/verify-accounts.sh, as MultiAccountRunTests does:
/// a scratch PHOTOS_BACKUP_SANDBOX and a fake runtime, never the app's own
/// record, settings or keychain, and never the real Messages library (the
/// conversation is made-up files).
@MainActor
final class MessagesConversationRunTests: XCTestCase {
    private static let address = "e2e.tester@example.com"
    private static let chat = "0123456789abcdef"
    private static let title = "Someone Private – iMessage"

    private static var credential: String {
        "androidId=0123456789abcdef&app=com.google.android.apps.photos&client_sig=0&Email="
            + address.replacingOccurrences(of: "@", with: "%40") + "&service=oauth2&Token=aas_et/E2E-FAKE-TOKEN-NOT-A-SECRET"
    }

    private var support: URL { AppEnvironment.supportDirectory }
    private var runtime: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["PHOTOS_BACKUP_BRIDGE"] ?? "/").deletingLastPathComponent() }
    private var ledgerURL: URL { runtime.appendingPathComponent("fake_gpmc_ledger.json") }
    private var account: String { GoogleSignIn.normalizedEmail(Self.address) }
    private var albumID: String { MessagesChatBackup.albumID(for: Self.chat) }

    override func setUpWithError() throws {
        try XCTSkipUnless(AppEnvironment.isSandboxed && ProcessInfo.processInfo.environment["PHOTOS_BACKUP_BRIDGE"] != nil,
                          "Run through scripts/verify-accounts.sh: it needs a scratch sandbox and the fake gpmc runtime.")
        XCTAssertFalse(AppEnvironment.keychainService.contains("ayush5harma"), "never the app's own keychain service")
        XCTAssertFalse(support.path.contains("Library/Application Support"), "never the app's own support directory")
        clean()
    }

    override func tearDown() {
        guard AppEnvironment.isSandboxed else { return }
        clean()
    }

    private func clean() {
        Keychain.refusedDeletesForTesting = []
        for account in Keychain.app.accounts() { try? Keychain.app.delete(account: account) }
        try? FileManager.default.removeItem(at: support)
        try? FileManager.default.removeItem(at: ledgerURL)
        try? FileManager.default.removeItem(at: runtime.appendingPathComponent("fake_gpmc_scenario.json"))
        AppEnvironment.defaults.removePersistentDomain(forName: AppEnvironment.bundleID + ".sandbox")
    }

    private func scenario(_ values: [String: Any]) throws {
        var values = values
        values["ledger"] = ledgerURL.path
        try JSONSerialization.data(withJSONObject: values).write(to: runtime.appendingPathComponent("fake_gpmc_scenario.json"))
    }

    private func ledger() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: ledgerURL)) as? [String: Any])
    }

    private func counter(_ name: String) throws -> Int {
        ((try ledger()["counters"] as? [String: Any])?[name] as? NSNumber)?.intValue ?? 0
    }

    private static func sha1(_ item: MessagesMediaItem) throws -> String {
        Insecure.SHA1.hash(data: try Data(contentsOf: URL(fileURLWithPath: item.path))).map { String(format: "%02x", $0) }.joined()
    }

    /// Made-up attachments, each with the date of the message that carried it.
    private func media(_ names: [String], sent: Date?) throws -> [MessagesMediaItem] {
        let folder = support.deletingLastPathComponent().appendingPathComponent("conversation", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try names.enumerated().map { index, name in
            let bytes = Data("\(name)-\(UUID().uuidString)".utf8)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let url = folder.appendingPathComponent("\(name).jpg")
            try bytes.write(to: url)
            return MessagesMediaItem(id: "messages:\(digest)", path: url.path, filename: "Messages-\(digest.prefix(12)).jpg",
                                     date: sent?.addingTimeInterval(Double(index) * 60))
        }
    }

    private func conversation(_ items: [MessagesMediaItem]) -> ConversationAlbums {
        ConversationAlbums(albums: [AlbumSnapshot(id: albumID, title: Self.title, kind: .user, assetIDs: items.map(\.id))], items: items)
    }

    private func signedIn() async throws -> AppModel {
        try scenario([:])
        let model = AppModel()
        model.settings.automatic = false
        await model.connect(pasted: Self.credential)
        XCTAssertEqual(model.runnableAccounts.map(\.id), [account])
        model.settings.messagesChats = [Self.chat]
        return model
    }

    private func settle(_ model: AppModel, timeout: TimeInterval = 90) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        try await Task.sleep(for: .milliseconds(300))
        while model.runner.isRunning || model.engine.isActive {
            XCTAssertLessThan(Date(), deadline, "the run did not end")
            if Date() > deadline { return }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    func testAConversationGoesIntoItsAlbumDatedByItsMessagesAndLeavesTheMainView() async throws {
        let model = try await signedIn()
        let sent = Date(timeIntervalSince1970: 1_600_000_000)
        let items = try media(["one", "two", "three"], sent: sent)

        model.engine.backUp(messages: items, conversations: conversation(items), includingPhotos: false)
        try await settle(model)

        let record = try XCTUnwrap(model.record(of: account))
        XCTAssertTrue(items.allSatisfy { record.uploaded[$0.id] != nil }, "every item is confirmed")
        XCTAssertEqual(record.mirrors[albumID]?.addedAssetIDs, Set(items.map(\.id)), "and recorded in the conversation's album")
        XCTAssertTrue(items.allSatisfy { record.uploaded[$0.id]?.archived == true }, "and archived")

        let google = try ledger()
        let albums = try XCTUnwrap(google["albums"] as? [String: [String: Any]])
        XCTAssertEqual(albums.count, 1, "one album, made once")
        XCTAssertEqual(albums.values.first?["name"] as? String, Self.title)
        XCTAssertEqual(Set(albums.values.first?["media_keys"] as? [String] ?? []), Set(items.compactMap { record.uploaded[$0.id]?.mediaKey }))
        let stored = try XCTUnwrap(google["items"] as? [String: [String: Any]])
        for (index, item) in items.enumerated() {
            let entry = try XCTUnwrap(stored[Self.sha1(item)])
            XCTAssertEqual((entry["time"] as? NSNumber)?.int64Value, Int64((sent.timeIntervalSince1970 + Double(index) * 60) * 1000),
                           "Google is given the date of the message, not of the file")
            XCTAssertEqual((entry["archived"] as? NSNumber)?.intValue, 1)
        }
        XCTAssertFalse(model.diagnostics.events.contains { $0.message.contains("Someone") || $0.message.contains("Private") },
                       "the timeline never names a conversation")

        // Nothing new: Google is asked for nothing.
        let before = try (counter("uploads"), counter("flag_calls"), albums.values.first?["media_keys"] as? [String])
        model.engine.backUp(messages: items, conversations: conversation(items), includingPhotos: false)
        try await settle(model)
        XCTAssertEqual(try counter("uploads"), before.0)
        XCTAssertEqual(try counter("flag_calls"), before.1)
        XCTAssertEqual((try ledger()["albums"] as? [String: [String: Any]])?.values.first?["media_keys"] as? [String], before.2)
    }

    /// A later message's photo joins the album the first run made.
    func testANewPhotoJoinsTheSameAlbum() async throws {
        let model = try await signedIn()
        let first = try media(["one"], sent: Date(timeIntervalSince1970: 1_600_000_000))
        model.engine.backUp(messages: first, conversations: conversation(first), includingPhotos: false)
        try await settle(model)
        let later = try media(["later"], sent: Date(timeIntervalSince1970: 1_650_000_000))

        model.engine.backUp(messages: later, conversations: conversation(first + later), includingPhotos: false)
        try await settle(model)

        let albums = try XCTUnwrap(try ledger()["albums"] as? [String: [String: Any]])
        XCTAssertEqual(albums.count, 1, "no second album")
        XCTAssertEqual((albums.values.first?["media_keys"] as? [String])?.count, 2)
        XCTAssertEqual(model.record(of: account)?.uploaded[later[0].id]?.archived, true)
    }

    /// The owner's rule for chats: what Google already had is put in the
    /// album and stays where it was.
    func testWhatGoogleAlreadyHadIsFiledAndStaysInTheMainView() async throws {
        let model = try await signedIn()
        let items = try media(["had", "new"], sent: Date(timeIntervalSince1970: 1_600_000_000))
        let had = try Self.sha1(items[0])
        try JSONSerialization.data(withJSONObject: [
            "media": [had: "key-google-had"],
            "items": [had: ["name": "elsewhere.jpg", "size": 1, "time": 1, "archived": 0, "favourite": 0]],
        ]).write(to: ledgerURL)

        model.engine.backUp(messages: items, conversations: conversation(items), includingPhotos: false)
        try await settle(model)

        let record = try XCTUnwrap(model.record(of: account))
        XCTAssertEqual(record.uploaded[items[0].id]?.existing, true)
        XCTAssertEqual(record.mirrors[albumID]?.addedAssetIDs, Set(items.map(\.id)), "both are in the album")
        XCTAssertNil(record.uploaded[items[0].id]?.archived, "what Google had is not archived")
        XCTAssertEqual(record.uploaded[items[1].id]?.archived, true)
        let stored = try XCTUnwrap(try ledger()["items"] as? [String: [String: Any]])
        XCTAssertEqual((stored[had]?["archived"] as? NSNumber)?.intValue, 0)
    }

    func testWithArchivingOffNothingLeavesTheMainView() async throws {
        let model = try await signedIn()
        model.settings.messagesChatsArchive = false
        let items = try media(["one", "two"], sent: Date(timeIntervalSince1970: 1_600_000_000))

        model.engine.backUp(messages: items, conversations: conversation(items), includingPhotos: false)
        try await settle(model)

        let record = try XCTUnwrap(model.record(of: account))
        XCTAssertEqual(record.mirrors[albumID]?.addedAssetIDs, Set(items.map(\.id)))
        XCTAssertTrue(items.allSatisfy { record.uploaded[$0.id]?.archived == nil })
        XCTAssertEqual(try counter("flag_calls"), 0)
    }

    /// Uploaded earlier by "Messages media" with no conversation chosen: the
    /// album is filled and archived from the record, with nothing sent again.
    func testItemsUploadedBeforeTheirConversationWasChosenAreFiledWithoutASecondUpload() async throws {
        let model = try await signedIn()
        let items = try media(["one", "two"], sent: nil)
        model.engine.backUp(messages: items, includingPhotos: false)
        try await settle(model)
        XCTAssertEqual(try counter("uploads"), 2)
        XCTAssertNil(model.record(of: account)?.mirrors[albumID])

        model.engine.backUp(messages: [], conversations: conversation(items), includingPhotos: false)
        try await settle(model)

        let record = try XCTUnwrap(model.record(of: account))
        XCTAssertEqual(try counter("uploads"), 2, "nothing is uploaded twice")
        XCTAssertEqual(record.mirrors[albumID]?.addedAssetIDs, Set(items.map(\.id)))
        XCTAssertTrue(items.allSatisfy { record.uploaded[$0.id]?.archived == true })
    }

    /// Two conversations as they were read, the second turned off since.
    private func twoConversations() throws -> (kept: [MessagesMediaItem], off: [MessagesMediaItem], albums: ConversationAlbums) {
        let sent = Date(timeIntervalSince1970: 1_600_000_000)
        let kept = try media(["kept"], sent: sent), off = try media(["off"], sent: sent)
        let other = MessagesChatBackup.albumID(for: "fedcba9876543210")
        let albums = ConversationAlbums(albums: [
            AlbumSnapshot(id: albumID, title: Self.title, kind: .user, assetIDs: kept.map(\.id)),
            AlbumSnapshot(id: other, title: "Another Private – iMessage", kind: .user, assetIDs: off.map(\.id)),
        ], items: kept + off)
        return (kept, off, albums)
    }

    /// Off means off at once: what was read of a conversation before its
    /// switch was turned off is neither sent nor filed by the run that follows.
    func testAConversationTurnedOffAfterItWasReadIsNeitherSentNorFiled() async throws {
        let model = try await signedIn()
        let read = try twoConversations()

        model.engine.backUp(messages: read.kept + read.off, conversations: read.albums, includingPhotos: false)
        try await settle(model)

        XCTAssertNotNil(model.state.uploaded[read.kept[0].id])
        XCTAssertNil(model.state.uploaded[read.off[0].id], "its switch is off")
        let google = try ledger()
        XCTAssertEqual(try counter("uploads"), 1)
        XCTAssertEqual((google["albums"] as? [String: [String: Any]])?.values.map { $0["name"] as? String }, [Self.title])
    }

    /// With all Messages media on, the same item is still Messages media: it
    /// is sent, into no album, and stays in the main view.
    func testWithAllMessagesMediaOnAnOffConversationIsSentWithoutAnAlbum() async throws {
        let model = try await signedIn()
        model.settings.messagesMedia = true
        let read = try twoConversations()

        model.engine.backUp(messages: read.kept + read.off, conversations: read.albums, includingPhotos: false)
        try await settle(model)

        XCTAssertNotNil(model.state.uploaded[read.off[0].id])
        let google = try ledger()
        XCTAssertEqual((google["albums"] as? [String: [String: Any]])?.values.map { $0["name"] as? String }, [Self.title])
        let stored = try XCTUnwrap(google["items"] as? [String: [String: Any]])
        XCTAssertEqual((stored[try Self.sha1(read.off[0])]?["archived"] as? NSNumber)?.intValue ?? 0, 0)
        XCTAssertEqual((stored[try Self.sha1(read.kept[0])]?["archived"] as? NSNumber)?.intValue, 1)
    }

    // MARK: - From the owner's choice

    /// A made-up Messages library under a home folder: two conversations,
    /// with the real table and column names. Built with the system sqlite3,
    /// as the app's own Messages scanner reads with it.
    private func library(chosen: String, other: String, sent: Date) throws -> (home: URL, chosen: [URL], other: URL) {
        let home = support.deletingLastPathComponent().appendingPathComponent("home", isDirectory: true)
        let attachments = home.appendingPathComponent("Library/Messages/Attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        func file(_ name: String) throws -> URL {
            let url = attachments.appendingPathComponent(name)
            try Data("\(name)-\(UUID().uuidString)".utf8).write(to: url)
            return url
        }
        let files = try [file("a1.jpg"), file("a2.mov")], off = try file("b1.jpg")
        func nanos(_ date: Date) -> Int64 { Int64(date.timeIntervalSinceReferenceDate) * 1_000_000_000 }
        let sql = """
        CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, style INTEGER, chat_identifier TEXT, service_name TEXT, display_name TEXT);
        CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
        CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, date INTEGER);
        CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, transfer_name TEXT, is_sticker INTEGER DEFAULT 0,
            hide_attachment INTEGER DEFAULT 0);
        CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER DEFAULT 0);
        CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
        CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
        INSERT INTO chat VALUES (1, 'any;-;\(chosen)', 45, '\(chosen)', 'iMessage', NULL), (2, 'any;-;\(other)', 45, '\(other)', 'iMessage', NULL);
        INSERT INTO handle VALUES (1, '\(chosen)', 'iMessage'), (2, '\(other)', 'iMessage');
        INSERT INTO chat_handle_join VALUES (1, 1), (2, 2);
        INSERT INTO message VALUES (1, 'm1', 'never read', \(nanos(sent))), (2, 'm2', 'never read', \(nanos(sent.addingTimeInterval(60)))),
            (3, 'm3', 'never read', \(nanos(sent)));
        INSERT INTO chat_message_join VALUES (1, 1, 0), (1, 2, 0), (2, 3, 0);
        INSERT INTO attachment (ROWID, guid, filename, transfer_name) VALUES
            (1, 'a1', '~/Library/Messages/Attachments/a1.jpg', 'IMG_1.jpg'),
            (2, 'a2', '~/Library/Messages/Attachments/a2.mov', 'IMG_2.mov'),
            (3, 'b1', '~/Library/Messages/Attachments/b1.jpg', 'IMG_3.jpg'),
            (4, 'gone', '~/Library/Messages/Attachments/never-downloaded.jpg', 'IMG_4.jpg');
        INSERT INTO message_attachment_join VALUES (1, 1), (2, 2), (3, 3), (2, 4);
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [home.appendingPathComponent("Library/Messages/chat.db").path, sql]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "the fixture database was made")
        return (home, files, off)
    }

    private static func sha1(_ url: URL) throws -> String {
        Insecure.SHA1.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    /// From the switch to Google: only the chosen conversation's files are
    /// sent, into an album titled after it, and the other is only listed.
    func testOnlyTheChosenConversationIsSentFromALibrary() async throws {
        let chosen = "+15550100", other = "+15550199"
        let sent = Date(timeIntervalSince1970: 1_600_000_000)
        let library = try library(chosen: chosen, other: other, sent: sent)
        let model = try await signedIn()
        model.messagesHome = library.home
        // Never the Contacts of the Mac the test runs on (reading them from
        // the test process also took 74 s, measured 2026-12-31).
        model.messagesContactNames = { HandleNames() }
        model.setMessagesChat(AccountLibrary.reference(for: chosen), on: true)
        model.setMessagesChat(Self.chat, on: false)
        XCTAssertEqual(model.settings.messagesChats, [AccountLibrary.reference(for: chosen)])
        XCTAssertFalse(model.settings.messagesMedia, "all Messages media stays off")

        await model.scanMessages(includingPhotos: false, trigger: .manual)
        try await settle(model)

        XCTAssertEqual(Set(model.messagesChatList.map(\.key)), [AccountLibrary.reference(for: chosen), AccountLibrary.reference(for: other)])
        XCTAssertEqual(model.messagesChatList.first { $0.key == AccountLibrary.reference(for: chosen) }?.skipped.notOnThisMac, 1)
        let google = try ledger()
        let stored = try XCTUnwrap(google["items"] as? [String: [String: Any]])
        XCTAssertEqual(Set(stored.keys), Set(try library.chosen.map(Self.sha1)), "only the chosen conversation's two files")
        XCTAssertNil(stored[try Self.sha1(library.other)])
        XCTAssertEqual((stored[try Self.sha1(library.chosen[1])]?["time"] as? NSNumber)?.int64Value, Int64((sent.timeIntervalSince1970 + 60) * 1000))
        XCTAssertTrue(stored.values.allSatisfy { ($0["archived"] as? NSNumber)?.intValue == 1 })
        let albums = try XCTUnwrap(google["albums"] as? [String: [String: Any]])
        XCTAssertEqual(albums.values.map { $0["name"] as? String }, ["\(chosen) – iMessage"])
        XCTAssertEqual((albums.values.first?["media_keys"] as? [String])?.count, 2)
        XCTAssertFalse(model.diagnostics.events.contains { $0.message.contains(chosen) || $0.message.contains(other) },
                       "no conversation is named in the timeline")
        if case let .ready(found, skipped, _) = model.visibleMessagesStatus {
            XCTAssertEqual(found, 2)
            XCTAssertEqual(skipped, 1, "the photo that is not on this Mac is its own count")
        } else {
            XCTFail("the scan did not end ready")
        }

        // Turned off: nothing more is read or sent, and nothing is unarchived.
        model.setMessagesChat(AccountLibrary.reference(for: chosen), on: false)
        XCTAssertEqual(model.visibleMessagesStatus, .off)
        await model.scanMessages(includingPhotos: false, trigger: .manual)
        try await settle(model)
        XCTAssertEqual(try counter("uploads"), 2)
    }

    /// Google refusing the album must not name the conversation anywhere, and
    /// nothing is archived that is not in its album.
    func testARefusedAlbumNamesNoConversationAndArchivesNothing() async throws {
        let model = try await signedIn()
        try scenario(["album_error": "400 Client Error: Bad Request for album Someone Private"])
        let items = try media(["one"], sent: Date(timeIntervalSince1970: 1_600_000_000))

        model.engine.backUp(messages: items, conversations: conversation(items), includingPhotos: false)
        try await settle(model)

        let record = try XCTUnwrap(model.record(of: account))
        XCTAssertNotNil(record.uploaded[items[0].id], "the upload itself is kept")
        XCTAssertNil(record.mirrors[albumID]?.googleAlbumID)
        XCTAssertNil(record.uploaded[items[0].id]?.archived)
        XCTAssertEqual(try counter("flag_calls"), 0)
        XCTAssertTrue(model.diagnostics.events.contains { $0.isProblem && $0.message.contains("conversation") })
        XCTAssertFalse(model.diagnostics.events.contains { $0.message.contains("Someone") || $0.message.contains("Private") })
        XCTAssertFalse(model.engine.lastError?.contains("Someone") ?? false)
    }
}
