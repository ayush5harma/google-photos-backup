import Foundation
@testable import PhotosBackup
@testable import PhotosBackupCore
import XCTest

/// WhatsApp as the Mac backs it up (#148): the real model, engine and bridge
/// against the fake gpmc, with a made-up data folder. Part of
/// MultiAccountRunTests, so scripts/verify-accounts.sh runs it in its sandbox.
/// Holds a read on its own thread, as an unanswered permission question does.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var count = 0
    var reads: Int { lock.withLock { count } }

    func pass() {
        lock.withLock { count += 1 }
        semaphore.wait()
        semaphore.signal()
    }

    func open() { semaphore.signal() }
}

extension MultiAccountRunTests {
    private static let sentAt = Date(timeIntervalSinceReferenceDate: 700_000_000)

    /// A made-up WhatsApp data folder: the three tables with only the columns
    /// the reader may use, and tiny files that are not real media.
    private final class Folder {
        let url: URL
        private let database: SQLiteDatabase
        private var chats = 0
        private var messages = 0

        init(in root: URL) throws {
            url = root.appendingPathComponent("wa-\(UUID().uuidString)/group.net.whatsapp.WhatsApp.shared", isDirectory: true)
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Message/Media"), withIntermediateDirectories: true)
            database = try SQLiteDatabase(creating: url.appendingPathComponent("ChatStorage.sqlite"))
            for table in ["""
                ZWACHATSESSION (Z_PK INTEGER PRIMARY KEY, ZCONTACTJID TEXT, ZPARTNERNAME TEXT, ZSESSIONTYPE INTEGER, \
                ZARCHIVED INTEGER, ZHIDDEN INTEGER, ZREMOVED INTEGER)
                """, """
                ZWAMESSAGE (Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER, ZMESSAGEDATE TIMESTAMP, ZMESSAGETYPE INTEGER, \
                ZISFROMME INTEGER)
                """, """
                ZWAMEDIAITEM (Z_PK INTEGER PRIMARY KEY, ZMEDIALOCALPATH TEXT, ZMESSAGE INTEGER, ZFILESIZE INTEGER, \
                ZMOVIEDURATION INTEGER)
                """] {
                try database.query("CREATE TABLE \(table)") { _ in }
            }
        }

        /// A new chat with one message per file; returns its row.
        @discardableResult
        func chat(_ name: String, files: [(String, String)]) throws -> Int {
            chats += 1
            try database.query("""
                INSERT INTO ZWACHATSESSION (Z_PK, ZCONTACTJID, ZPARTNERNAME, ZARCHIVED, ZHIDDEN, ZREMOVED) \
                VALUES (\(chats), ?, ?, 0, 0, 0)
                """, [.text("\(chats)@s.whatsapp.net"), .text(name)]) { _ in }
            try add(files, to: chats)
            return chats
        }

        func add(_ files: [(String, String)], to chat: Int) throws {
            for (file, content) in files {
                messages += 1
                try database.query("""
                    INSERT INTO ZWAMESSAGE (Z_PK, ZCHATSESSION, ZMESSAGEDATE, ZMESSAGETYPE) \
                    VALUES (\(messages), \(chat), 700000000, 1)
                    """) { _ in }
                try database.query("INSERT INTO ZWAMEDIAITEM (ZMEDIALOCALPATH, ZMESSAGE) VALUES (?, \(messages))",
                                   [.text("Media/\(file)")]) { _ in }
                try Data(content.utf8).write(to: url.appendingPathComponent("Message/Media/\(file)"))
            }
        }

        /// Every file with its bytes and modified time: the folder is only read.
        func contents() throws -> [String: String] {
            var found: [String: String] = [:]
            for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) {
                let file = url.appendingPathComponent(path)
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: file.path, isDirectory: &directory), !directory.boolValue else { continue }
                let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
                found[path] = "\(modified?.timeIntervalSince1970 ?? 0) \(try Data(contentsOf: file).base64EncodedString())"
            }
            return found
        }
    }

    private func folder() throws -> Folder { try Folder(in: support.deletingLastPathComponent()) }

    private func choose(_ folder: Folder, on names: [String], _ model: AppModel) async {
        await model.whatsApp.choose(folder.url).value
        model.whatsApp.set(model.whatsApp.chats.filter { names.contains($0.name ?? "") }.map(\.key), on: true)
        XCTAssertEqual(model.whatsApp.chatsOn, names.count)
        // Turning a chat on starts a read of its files.
        for _ in 0..<200 where !model.whatsApp.isReady { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(model.whatsApp.isReady)
    }

    /// Stand-ins take the place of the selected Photos albums.
    private func standIn(_ photos: [MessagesMediaItem], _ model: AppModel) {
        model.runner.turn = { _, trigger in
            model.engine.standInsForTesting = photos
            model.engine.start(trigger: trigger)
        }
    }

    private func ledger() throws -> [String: Any] {
        let url = runtime.appendingPathComponent("fake_gpmc_ledger.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// Where the fake keeps one account's media and albums (per_account).
    private func space(of email: String) throws -> [String: Any] {
        let accounts = try XCTUnwrap(try ledger()["accounts"] as? [String: Any])
        return try XCTUnwrap(accounts[email] as? [String: Any])
    }

    private func albums(of email: String) throws -> [String: [String]] {
        let albums = try XCTUnwrap(try space(of: email)["albums"] as? [String: [String: Any]])
        return Dictionary(albums.values.map { ($0["name"] as? String ?? "", $0["media_keys"] as? [String] ?? []) },
                          uniquingKeysWith: { first, _ in first + ["a second album of one name"] })
    }

    /// Everything written that a report or a person's screenshot of the
    /// timeline could carry, and what the engine shows as its last error.
    private func written(_ model: AppModel) -> String {
        let files = ["events.json", "history.json"].map { (try? String(contentsOf: support.appendingPathComponent($0), encoding: .utf8)) ?? "" }
        return (model.diagnostics.events.map(\.message) + [model.engine.lastError ?? ""] + files).joined(separator: "\n")
    }

    private func oneAccount() async throws -> AppModel {
        try scenario(["per_account": true])
        let model = AppModel()
        model.settings.automatic = false
        await model.connect(pasted: Self.credential(Self.first))
        try await settle(model)
        return model
    }

    private func until(_ what: String, seconds: TimeInterval = 10, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), what)
    }

    private func sentNames() throws -> [String] {
        try uploads().filter { $0["status"] as? String == "uploaded" }.compactMap { $0["filename"] as? String }
    }

    private func leftLines(_ model: AppModel) -> [String] {
        model.diagnostics.events.map(\.message).filter { $0.hasPrefix("WhatsApp was left for later") }
    }

    /// A folder with one chat on, read, and due to be read again by the next
    /// run.
    private func chosen(_ model: AppModel) async throws -> Folder {
        let whatsApp = try folder()
        try whatsApp.chat("Secret Club", files: [("alpha-1.jpg", "alpha")])
        await choose(whatsApp, on: ["Secret Club"], model)
        model.whatsApp.wait()
        return whatsApp
    }

    func testAReadThatNeverReturnsHoldsNoBackup() async throws {
        let model = try await oneAccount()
        _ = try await chosen(model)
        let gate = Gate()
        model.whatsApp.willScan = { gate.pass() }
        defer { gate.open() }
        model.engine.chatReadLimit = .milliseconds(500)
        standIn(try items(1, tag: "photo", prefix: "photo:"), model)

        model.startBackupNow()
        try await settle(model, timeout: 15)
        XCTAssertFalse(model.engine.isActive)
        XCTAssertEqual(try sentNames().count, 1, "the photo went")
        XCTAssertEqual(leftLines(model).count, 1)
        XCTAssertEqual(gate.reads, 1)

        // The next run waits for nothing and starts no second read.
        standIn(try items(1, tag: "later", prefix: "photo:"), model)
        let began = Date()
        model.startBackupNow()
        try await settle(model, timeout: 15)
        XCTAssertLessThan(Date().timeIntervalSince(began), 8)
        XCTAssertEqual(try sentNames().count, 2)
        XCTAssertEqual(gate.reads, 1)
        XCTAssertEqual(leftLines(model).count, 1, "said once")

        gate.open()
        await until("the read came back") { !model.whatsApp.isOverdue }
        model.startBackupNow()
        try await settle(model)
        XCTAssertTrue(try sentNames().contains("alpha-1.jpg"))
    }

    func testPauseCallsOffTheReadARunWaitsFor() async throws {
        let model = try await oneAccount()
        _ = try await chosen(model)
        let gate = Gate()
        model.whatsApp.willScan = { gate.pass() }
        defer { gate.open() }
        standIn([], model)

        model.startBackupNow()
        await until("the run reads") { gate.reads == 1 }
        model.engine.pauseAfterCurrent()
        await until("paused without the read", seconds: 5) { model.engine.phase == .paused }
        XCTAssertEqual(leftLines(model), [])

        gate.open()
        model.engine.resume()
        try await settle(model)
        XCTAssertEqual(try sentNames(), ["alpha-1.jpg"])
    }

    func testResumingStraightAfterAPauseReadsAgain() async throws {
        let model = try await oneAccount()
        _ = try await chosen(model)
        let gate = Gate()
        model.whatsApp.willScan = { gate.pass() }
        defer { gate.open() }
        standIn([], model)

        model.startBackupNow()
        await until("the run reads") { gate.reads == 1 }
        model.engine.pauseAfterCurrent()
        model.engine.resume()
        gate.open()
        try await settle(model)
        XCTAssertEqual(leftLines(model), [], "nothing was wrong with the folder")
        XCTAssertEqual(try sentNames(), ["alpha-1.jpg"])
    }

    func testAFolderThatCannotBeReadIsSaidOnceUntilARead() async throws {
        let model = try await oneAccount()
        let whatsApp = try await chosen(model)
        let database = whatsApp.url.appendingPathComponent("ChatStorage.sqlite")
        let away = whatsApp.url.appendingPathComponent("away")
        standIn([], model)

        try FileManager.default.moveItem(at: database, to: away)
        for _ in 0..<2 {
            model.startBackupNow()
            try await settle(model)
        }
        XCTAssertEqual(leftLines(model).count, 1)

        try FileManager.default.moveItem(at: away, to: database)
        model.startBackupNow()
        try await settle(model)
        XCTAssertEqual(try sentNames(), ["alpha-1.jpg"])

        model.whatsApp.wait()
        try FileManager.default.moveItem(at: database, to: away)
        model.startBackupNow()
        try await settle(model)
        XCTAssertEqual(leftLines(model).count, 2, "said again after a read that worked")
    }

    /// A read copies the message database and may raise macOS's question, also
    /// at a hidden start at login.
    func testALaunchReadsTheSavedFolderOnlyForAChatThatIsOn() async throws {
        let picking = AppModel()
        picking.settings.automatic = false
        let whatsApp = try folder()
        try whatsApp.chat("Secret Club", files: [("alpha-1.jpg", "alpha")])
        await picking.whatsApp.choose(whatsApp.url).value

        let gate = Gate()
        gate.open()
        let idle = AppModel()
        idle.whatsApp.willScan = { gate.pass() }
        await idle.launch()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(gate.reads, 0, "every chat is off")
        XCTAssertNil(idle.whatsApp.status)
        // Settings reads it when the WhatsApp group appears.
        idle.whatsApp.restore()
        await until("read for Settings") { idle.whatsApp.chats.count == 1 }

        idle.whatsApp.set(idle.whatsApp.chats.map(\.key), on: true)
        let wanted = AppModel()
        wanted.whatsApp.willScan = { gate.pass() }
        let before = gate.reads
        await wanted.launch()
        await until("read at launch") { wanted.whatsApp.chats.count == 1 }
        XCTAssertEqual(gate.reads, before + 1)
    }

    func testAChatTurnedOffAfterItsFilesWereCopiedLeavesNoRowWaiting() async throws {
        let model = try await oneAccount()
        let whatsApp = try folder()
        try whatsApp.chat("Secret Club", files: [("alpha-1.jpg", "alpha")])
        try whatsApp.chat("Other Club", files: [("beta-1.jpg", "beta")])
        await choose(whatsApp, on: ["Secret Club", "Other Club"], model)
        try scenario(["per_account": true, "delay": 1.5])
        standIn([], model)

        model.startBackupNow()
        await until("one chat's file is being sent") { model.engine.mostAccountsSendingForTesting == 1 }
        model.whatsApp.set(model.whatsApp.chats.map(\.key), on: false)
        try await settle(model)
        XCTAssertEqual(try sentNames().count, 1)
        XCTAssertEqual(Set(model.engine.activity.map { $0.status.label }),
                       [ActivityItem.Status.uploaded.label, ActivityItem.Status.stopped.label])
        XCTAssertEqual(model.engine.runTotal, 1)
        XCTAssertEqual(model.engine.runDone, 1)
    }

    func testAFolderThatWentAwayStopsTheChatsAndFailsNothing() async throws {
        let model = try await oneAccount()
        let whatsApp = try folder()
        try whatsApp.chat("Secret Club", files: [("alpha-1.jpg", "alpha"), ("alpha-2.jpg", "more")])
        // Read by the pick, so the run takes that read and does not make one.
        await choose(whatsApp, on: ["Secret Club"], model)
        try FileManager.default.removeItem(at: whatsApp.url)
        standIn(try items(1, tag: "photo", prefix: "photo:"), model)

        model.startBackupNow()
        try await settle(model)
        XCTAssertEqual(try sentNames().count, 1, "the photo went")
        XCTAssertEqual(leftLines(model), ["WhatsApp was left for later: its folder is not there."])
        XCTAssertFalse(model.engine.activity.contains { if case .failed = $0.status { true } else { false } })
        XCTAssertFalse(model.engine.activity.contains { !$0.status.isFinished })
        XCTAssertEqual(model.engine.runTotal, 1)
        XCTAssertEqual(model.engine.runDone, 1)
    }

    func testWhatsAppChatsFollowPhotosIntoOneAlbumEachForEveryAccount() async throws {
        let emails = [Self.first, "e2e.second@example.com"]
        try scenario(["per_account": true])
        let model = try await twoAccounts()
        let whatsApp = try folder()
        try whatsApp.chat("Secret Club", files: [("alpha-1.jpg", "alpha"), ("twice-1.jpg", "both")])
        try whatsApp.chat("Family Trip", files: [("twice-2.jpg", "both"), ("beta-1.jpg", "beta")])
        try whatsApp.chat("Left Off", files: [("zeta-1.jpg", "zeta")])
        let before = try whatsApp.contents()
        await choose(whatsApp, on: ["Secret Club", "Family Trip"], model)
        let photos = try items(2, tag: "photo", prefix: "photo:")
        standIn(photos, model)

        model.startBackupNow()
        try await settle(model)

        for email in emails {
            let sent = try uploads().filter { $0["account"] as? String == email && $0["status"] as? String == "uploaded" }
            let names = sent.compactMap { $0["filename"] as? String }
            XCTAssertEqual(names.count, 5, "two photos, and three WhatsApp files for two chats that share one")
            XCTAssertTrue(names.prefix(2).allSatisfy { $0.hasPrefix("Messages-") }, "Photos go first: \(names)")
            XCTAssertFalse(names.contains("zeta-1.jpg"), "a chat that is off is not sent")
            let made = try albums(of: email)
            XCTAssertEqual(Set(made.keys), ["WhatsApp \u{2013} Secret Club", "WhatsApp \u{2013} Family Trip"])
            XCTAssertEqual(made.values.map(\.count), [2, 2])
            XCTAssertEqual(Set(made.values.flatMap { $0 }).count, 3, "the shared file is one upload in both")
            let stored = try XCTUnwrap(try space(of: email)["items"] as? [String: [String: Any]])
            let times = stored.values.filter { !($0["name"] as? String ?? "").hasPrefix("Messages-") }.compactMap { $0["time"] as? Int }
            XCTAssertEqual(times, Array(repeating: Int(Self.sentAt.timeIntervalSince1970 * 1000), count: 3), "dated by the message")
        }
        for account in model.accounts {
            let links = model.record(of: account.id)?.mirrors.filter { WhatsAppBackup.isChatAlbum($0.key) } ?? [:]
            XCTAssertEqual(links.count, 2, "each account remembers each chat's album by the chat's key")
            XCTAssertTrue(links.values.allSatisfy { $0.googleAlbumID != nil && $0.addedAssetIDs.count == 2 })
        }
        XCTAssertEqual(try whatsApp.contents(), before, "nothing in the WhatsApp folder changed")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: model.paths.staging.path), [])
        XCTAssertEqual(model.summary.backedUp, 3)
        XCTAssertEqual(model.summary.pending, 0)
        let text = written(model)
        for name in ["Secret Club", "Family Trip", "Left Off", "alpha-1", "twice-", "beta-1", "s.whatsapp.net"] {
            XCTAssertFalse(text.contains(name), "\(name) is in the timeline or history")
        }

        let count = try uploads().count
        model.startBackupNow()
        try await settle(model)
        XCTAssertEqual(try uploads().count, count, "nothing is sent twice")
        for email in emails { XCTAssertEqual(try albums(of: email).count, 2) }

        // Forgotten: nothing of it is planned again.
        model.whatsApp.forget()
        model.startBackupNow()
        try await settle(model)
        XCTAssertEqual(try uploads().count, count)
        XCTAssertEqual(model.summary.total, 0)
    }

    func testAChatsHeldAlbumAddsNeverNameTheChat() async throws {
        try scenario(["per_account": true])
        let model = AppModel()
        model.settings.automatic = false
        await model.connect(pasted: Self.credential(Self.first))
        try await settle(model)
        let whatsApp = try folder()
        let chat = try whatsApp.chat("Secret Club", files: [("first-1.jpg", "first")])
        await choose(whatsApp, on: ["Secret Club"], model)
        standIn([], model)
        model.startBackupNow()
        try await settle(model)
        XCTAssertEqual(try albums(of: Self.first).values.map(\.count), [1])

        let more = BackupPlanner.linkedAlbumAddLimit + 1
        try whatsApp.add((0..<more).map { ("more-\($0).jpg", "more \($0)") }, to: chat)
        await model.whatsApp.choose(whatsApp.url).value
        model.startBackupNow()
        try await settle(model)
        XCTAssertEqual(try albums(of: Self.first).values.map(\.count), [1], "held, not added")
        let notice = try XCTUnwrap(model.heldAlbumAdds.first)
        XCTAssertEqual(model.heldAlbumAdds.count, 1)
        XCTAssertTrue(WhatsAppBackup.isChatAlbum(notice.held.albumID))
        XCTAssertEqual(notice.count, more)
        XCTAssertTrue(written(model).contains("a WhatsApp chat"))

        model.addHeldPhotos(notice)
        try await settle(model)
        XCTAssertEqual(try albums(of: Self.first).values.map(\.count), [more + 1])
        XCTAssertEqual(model.heldAlbumAdds.count, 0)
        XCTAssertFalse(written(model).contains("Secret Club"))
    }

    func testARefusedChatAlbumSaysNothingOfTheChat() async throws {
        // Google's words can echo the album's name.
        try scenario(["per_account": true, "album_error": "500 Server Error: no album Secret Club"])
        let model = AppModel()
        model.settings.automatic = false
        await model.connect(pasted: Self.credential(Self.first))
        try await settle(model)
        let whatsApp = try folder()
        try whatsApp.chat("Secret Club", files: [("alpha-1.jpg", "alpha")])
        await choose(whatsApp, on: ["Secret Club"], model)
        standIn([], model)

        model.startBackupNow()
        try await settle(model)
        XCTAssertEqual(try uploads().filter { $0["status"] as? String == "uploaded" }.count, 1, "backed up all the same")
        let record = try XCTUnwrap(model.record(of: GoogleSignIn.normalizedEmail(Self.first)))
        XCTAssertEqual(record.uploaded.count, 1)
        XCTAssertTrue(record.mirrors.values.allSatisfy { $0.googleAlbumID == nil })
        let text = written(model)
        XCTAssertTrue(text.contains("album for a WhatsApp chat"))
        XCTAssertFalse(text.contains("Secret Club"))
    }
}
