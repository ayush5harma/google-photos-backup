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
