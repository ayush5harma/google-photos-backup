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
        // The made-up Messages library: each test builds its own.
        try? FileManager.default.removeItem(at: support.deletingLastPathComponent().appendingPathComponent("home", isDirectory: true))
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
    private func media(_ names: [String], sent: Date?, chat: String? = nil) throws -> [MessagesMediaItem] {
        let folder = support.deletingLastPathComponent().appendingPathComponent("conversation", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try names.enumerated().map { index, name in
            let bytes = Data("\(name)-\(UUID().uuidString)".utf8)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let url = folder.appendingPathComponent("\(name).jpg")
            try bytes.write(to: url)
            return MessagesMediaItem(id: "messages:\(digest)", path: url.path, filename: "Messages-\(digest.prefix(12)).jpg",
                                     date: sent?.addingTimeInterval(Double(index) * 60), chats: [chat ?? Self.chat])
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
        let kept = try media(["kept"], sent: sent), off = try media(["off"], sent: sent, chat: "fedcba9876543210")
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

    /// What a pause, a run that ended early or Retry leaves queued has no
    /// album beside it: the item itself says which conversation it was read
    /// for, and is asked again before every batch.
    func testAQueuedItemOfAConversationTurnedOffIsNotSent() async throws {
        let model = try await signedIn()
        let other = "fedcba9876543210"
        model.setMessagesChats([Self.chat, other])
        let queued = try media(["left-queued"], sent: Date(timeIntervalSince1970: 1_600_000_000), chat: other)

        // Queued while its conversation is on, turned off before the run's
        // first batch: both happen before the run's task gets a turn.
        model.engine.backUp(messages: queued, includingPhotos: false)
        model.setMessagesChat(other, on: false)
        try await settle(model)

        XCTAssertNil(model.state.uploaded[queued[0].id], "its conversation is off")
        XCTAssertEqual((try? counter("uploads")) ?? 0, 0, "nothing was sent")
    }

    /// Uploaded by a version that kept no hash, so archiving needs the file.
    /// A backup that did not read the conversation (its read failed, or it
    /// was turned on since) must not write the item off: it is asked again.
    func testAnItemWhoseConversationWasNotReadThisTimeIsNotWrittenOff() async throws {
        let model = try await signedIn()
        model.settings.messagesChatsArchive = false
        let items = try media(["a", "b"], sent: Date(timeIntervalSince1970: 1_600_000_000))
        model.engine.backUp(messages: items, conversations: conversation(items), includingPhotos: false)
        try await settle(model)
        for item in items { model.state.uploaded[item.id]?.sha1 = nil }
        model.settings.messagesChatsArchive = true

        model.engine.backUp(messages: [], conversations: ConversationAlbums(), includingPhotos: false)
        try await settle(model)

        XCTAssertEqual(try counter("flag_calls"), 0)
        XCTAssertTrue(items.allSatisfy { model.state.uploaded[$0.id]?.unarchivable != true }, "not written off")

        model.engine.backUp(messages: [], conversations: conversation(items), includingPhotos: false)
        try await settle(model)

        let stored = try XCTUnwrap(try ledger()["items"] as? [String: [String: Any]])
        XCTAssertTrue(stored.values.allSatisfy { ($0["archived"] as? NSNumber)?.intValue == 1 }, "archived once its files were read")
    }

    /// Turning the last conversation off is not Stop: what else the backup
    /// has to do stays.
    func testTurningTheLastConversationOffLeavesTheRestOfTheBackup() async throws {
        let model = try await signedIn()
        model.engine.setPickedForTesting(["picked-1"])

        model.setMessagesChats([])

        let planned = model.engine.planPass(settings: model.settings).flatMap { step -> [String] in
            if case let .upload(_, _, ids) = step { return ids }
            return []
        }
        XCTAssertEqual(planned, ["picked-1"], "the photos chosen by hand are still to go")
        XCTAssertEqual(model.visibleMessagesStatus, .off)
        // No pick may be left queued: a run would export it, and exports
        // reach PhotoKit.
        model.engine.setPickedForTesting([])
    }

    /// The rule that keeps a photo of yours in the main view, through the
    /// engine: an item whose bytes the Photos library also backed up is filed
    /// and never archived. (That the Photos passes of a run come before the
    /// archive step cannot be shown here: a Photos export needs PhotoKit.)
    func testAnItemThatIsAlsoBackedUpFromPhotosIsFiledAndStaysInTheMainView() async throws {
        let model = try await signedIn()
        let items = try media(["also-in-photos", "only-here"], sent: Date(timeIntervalSince1970: 1_600_000_000))
        let key = "fake-" + (try Self.sha1(items[0])).prefix(24)
        model.state.recordUpload(assetID: "photos-asset", mediaKey: String(key), existing: true)

        model.engine.backUp(messages: items, conversations: conversation(items), includingPhotos: false)
        try await settle(model)

        XCTAssertEqual(model.state.mirrors[albumID]?.addedAssetIDs, Set(items.map(\.id)))
        let stored = try XCTUnwrap(try ledger()["items"] as? [String: [String: Any]])
        XCTAssertEqual((stored[try Self.sha1(items[0])]?["archived"] as? NSNumber)?.intValue ?? 0, 0)
        XCTAssertEqual((stored[try Self.sha1(items[1])]?["archived"] as? NSNumber)?.intValue, 1)
    }

    /// Backed up, then cleared from Messages: what the album holds is still
    /// archived by the hash its record kept, with no file left to read.
    func testWhatTheAlbumHoldsIsArchivedAfterItsFilesLeftMessages() async throws {
        let model = try await signedIn()
        model.settings.messagesChatsArchive = false
        let items = try media(["a", "b"], sent: Date(timeIntervalSince1970: 1_600_000_000))
        model.engine.backUp(messages: items, conversations: conversation(items), includingPhotos: false)
        try await settle(model)
        XCTAssertEqual(try counter("flag_calls"), 0)
        for item in items { try FileManager.default.removeItem(atPath: item.path) }

        model.settings.messagesChatsArchive = true
        model.engine.backUp(messages: [], conversations: ConversationAlbums(), includingPhotos: false)
        try await settle(model)

        let stored = try XCTUnwrap(try ledger()["items"] as? [String: [String: Any]])
        XCTAssertEqual(stored.count, 2)
        XCTAssertTrue(stored.values.allSatisfy { ($0["archived"] as? NSNumber)?.intValue == 1 })
        XCTAssertEqual(try counter("uploads"), 2, "nothing was sent again")
    }

    /// More than Google takes in one album call: filed 500 at a time, each
    /// step recorded, so a run cut short leaves an album the app knows.
    func testALargeConversationIsFiledFiveHundredAtATime() async throws {
        let model = try await signedIn()
        let items = try media((0..<501).map { "n\($0)" }, sent: Date(timeIntervalSince1970: 1_600_000_000))

        model.engine.backUp(messages: items, conversations: conversation(items), includingPhotos: false)
        try await settle(model, timeout: 300)

        XCTAssertEqual(model.state.mirrors[albumID]?.addedAssetIDs.count, 501)
        let albums = try XCTUnwrap(try ledger()["albums"] as? [String: [String: Any]])
        XCTAssertEqual(albums.count, 1)
        XCTAssertEqual((albums.values.first?["media_keys"] as? [String])?.count, 501)
        let filed = model.diagnostics.events.map(\.message).filter { $0.contains("to a conversation's album") }
        XCTAssertEqual(filed.count, 2, "one line a step: 500, then 1")
        XCTAssertTrue(filed.contains { $0.contains("500 items") } && filed.contains { $0.contains("1 item ") })
    }

    /// The account the choices were made for is gone: they go with it, so a
    /// sign-in to another account sends nothing unasked.
    func testRemovingTheOnlyAccountClearsTheChosenConversations() async throws {
        let model = try await signedIn()
        XCTAssertEqual(model.settings.messagesChats, [Self.chat])

        await model.removeAccount(account)

        XCTAssertEqual(model.settings.messagesChats, [])
        XCTAssertEqual(model.visibleMessagesStatus, .off)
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

    /// A switch turned on while the library is being read must not throw the
    /// read away: it may be the Messages part of a whole backup.
    func testTurningAnotherConversationOnDuringTheReadDoesNotAbandonIt() async throws {
        let chosen = "+15550100", other = "+15550199"
        let library = try library(chosen: chosen, other: other, sent: Date(timeIntervalSince1970: 1_600_000_000))
        let model = try await signedIn()
        model.messagesHome = library.home
        model.setMessagesChats([AccountLibrary.reference(for: chosen)])
        // Runs inside the scan, before the files are read.
        model.messagesContactNames = {
            model.setMessagesChat(AccountLibrary.reference(for: other), on: true)
            return HandleNames()
        }

        await model.scanMessages(includingPhotos: false, trigger: .manual)
        try await settle(model)

        let stored = try XCTUnwrap(try ledger()["items"] as? [String: [String: Any]])
        XCTAssertEqual(Set(stored.keys), Set(try library.chosen.map(Self.sha1)), "the conversation chosen before the read is backed up")
    }

    /// A switch turned off while the library is being read: that
    /// conversation's files are not opened from then on, and the rest go on.
    func testAConversationTurnedOffDuringTheReadIsNotOpened() async throws {
        let chosen = "+15550100", other = "+15550199"
        let library = try library(chosen: chosen, other: other, sent: Date(timeIntervalSince1970: 1_600_000_000))
        let model = try await signedIn()
        model.messagesHome = library.home
        model.setMessagesChats([AccountLibrary.reference(for: chosen), AccountLibrary.reference(for: other)])
        model.messagesContactNames = {
            model.setMessagesChat(AccountLibrary.reference(for: chosen), on: false)
            return HandleNames()
        }

        await model.scanMessages(includingPhotos: false, trigger: .manual)
        try await settle(model)

        let stored = try XCTUnwrap(try ledger()["items"] as? [String: [String: Any]])
        XCTAssertEqual(Set(stored.keys), [try Self.sha1(library.other)], "only the conversation still on")
        let cache = try JSONDecoder().decode([WhatsAppFileStamp: String].self,
                                             from: Data(contentsOf: support.appendingPathComponent("messages-chat-hashes.json")))
        XCTAssertEqual(cache.count, 1, "the other conversation's two files were never opened")
    }

    /// The Conversations sheet opened during a scan: its list is read then,
    /// not after a wait that may never end.
    func testTheListIsReadWhileAScanIsReading() async throws {
        let chosen = "+15550100", other = "+15550199"
        let library = try library(chosen: chosen, other: other, sent: Date(timeIntervalSince1970: 1_600_000_000))
        let model = try await signedIn()
        model.messagesHome = library.home
        model.setMessagesChats([AccountLibrary.reference(for: chosen)])
        var asked = false
        var listed: Int?
        model.messagesContactNames = {
            // The first ask is the scan's; the list's own ask ends here.
            guard !asked else { return HandleNames() }
            asked = true
            await model.loadMessagesChats()
            listed = model.messagesChatListState == .loaded ? model.messagesChatList.count : nil
            return HandleNames()
        }

        await model.scanMessages(includingPhotos: false, trigger: .manual)
        try await settle(model)

        XCTAssertEqual(listed, 2, "both conversations were listed during the scan")
    }

    /// Stopped while the names were being fetched, before the read began: no
    /// file is opened for a scan that is already over.
    func testAScanStoppedBeforeItsReadBeganOpensNothing() async throws {
        let chosen = "+15550100", other = "+15550199"
        let library = try library(chosen: chosen, other: other, sent: Date(timeIntervalSince1970: 1_600_000_000))
        let model = try await signedIn()
        model.messagesHome = library.home
        model.setMessagesChats([AccountLibrary.reference(for: chosen)])
        model.messagesContactNames = {
            model.cancelMessagesScan()
            return HandleNames()
        }

        await model.scanMessages(includingPhotos: false, trigger: .manual)
        try await settle(model)

        XCTAssertEqual((try? counter("uploads")) ?? 0, 0)
        let cache = (try? Data(contentsOf: support.appendingPathComponent("messages-chat-hashes.json")))
            .flatMap { try? JSONDecoder().decode([WhatsAppFileStamp: String].self, from: $0) } ?? [:]
        XCTAssertTrue(cache.isEmpty, "no file was opened")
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
        let said = try XCTUnwrap(model.engine.lastError, "the failure is told")
        XCTAssertFalse(said.contains("Someone") || said.contains("Private"))
    }
}
