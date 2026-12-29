import CryptoKit
import Foundation
import Testing
@testable import PhotosBackupCore

/// The archive step as a run takes it: made-up files, a record per account and
/// a stand-in for the app and Google.
@MainActor @Suite struct WhatsAppArchiveRunTests {
    @Test func eachChatIsOneCallAndWhatGoogleConfirmedIsRecorded() async throws {
        let run = try ArchiveFixture()
        let outcome = await run.archive()
        #expect(run.calls.map(\.keys) == [[run.key("one"), run.key("two")], [run.key("three")]])
        #expect(run.archived("p") == ["one", "two", "three"])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 3))
    }

    @Test func oneAccountFailingDoesNotStopTheNext() async throws {
        let run = try ArchiveFixture(accounts: ["p", "q"])
        run.answer = { account, _ throws(GooglePhotosError) in
            if account == "p" { throw .network("offline") }
        }
        let outcome = await run.archive()
        #expect(run.calls.map(\.account) == ["p", "q", "q"])
        #expect(run.archived("p").isEmpty)
        #expect(run.archived("q") == ["one", "two", "three"])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 3, failed: 3))
    }

    @Test func whatGoogleAlreadyHadAndWhatPhotosSendsThisRunAreNotSent() async throws {
        let run = try ArchiveFixture()
        run.states["p"]?.recordUpload(assetID: run.id("one"), mediaKey: "m", existing: true)
        run.states["p"]?.recordAlbum(run.album("a"), googleAlbumID: "A", added: [run.id("one")])
        let outcome = await run.archive(photos: [run.sha1("two")])
        #expect(run.calls.map(\.keys) == [[run.key("three")]])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 1))
    }

    @Test func aFileThatChangedSinceIsNotSent() async throws {
        let run = try ArchiveFixture()
        try Data("other bytes".utf8).write(to: run.url("two"))
        await run.archive()
        #expect(run.calls.flatMap(\.keys) == [run.key("one"), run.key("three")])
    }

    /// Offline, or a "When to back up" condition: nothing is waited for, the
    /// next run archives.
    @Test func aHoldWhenTheStepStartsSendsNothingAndAFreeAccountStillGoes() async throws {
        let run = try ArchiveFixture(accounts: ["p", "q"])
        run.held = ["p"]
        let outcome = await run.archive()
        #expect(run.calls.map(\.account) == ["q", "q"])
        #expect(run.archived("p").isEmpty)
        #expect(outcome == WhatsAppArchive.Outcome(archived: 3))
    }

    @Test func aHoldThatArrivesBetweenCallsStopsBeforeTheNext() async throws {
        let run = try ArchiveFixture()
        run.answer = { account, _ throws(GooglePhotosError) in run.held = [account] }
        let outcome = await run.archive()
        #expect(run.calls.map(\.keys) == [[run.key("one"), run.key("two")]])
        #expect(run.archived("p") == ["one", "two"])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 2))
    }

    /// Pause sets a flag and cancels nothing, so the step has to ask.
    @Test func pauseOrStopEndsTheStepBeforeTheNextRequest() async throws {
        let run = try ArchiveFixture(accounts: ["p", "q"])
        run.answer = { _, _ throws(GooglePhotosError) in run.isHalting = true }
        let outcome = await run.archive()
        #expect(run.calls.map(\.account) == ["p"])
        #expect(run.archived("p") == ["one", "two"])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 2))
    }

    /// Pause while the step looks at a file: nothing more is asked of Google.
    @Test func pauseWhileAHoldIsAskedSendsNothing() async throws {
        let run = try ArchiveFixture()
        run.whileAskingHold = { run.isHalting = true }
        let outcome = await run.archive()
        #expect(run.calls.isEmpty)
        #expect(outcome == WhatsAppArchive.Outcome())
    }

    @Test func theSwitchTurnedOffMidStepEndsItForEveryAccount() async throws {
        let run = try ArchiveFixture(accounts: ["p", "q"])
        run.answer = { _, _ throws(GooglePhotosError) in run.isOn = false }
        let outcome = await run.archive()
        #expect(run.calls.map(\.account) == ["p"])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 2))
    }

    @Test func aRecordThatKeptItsHashNeedsNoFileEvenOneDeletedSince() async throws {
        let run = try ArchiveFixture()
        run.keepHashes()
        try run.delete("one")
        try run.forget("two")
        let outcome = await run.archive()
        #expect(run.calls.map(\.keys) == [[run.key("one"), run.key("two")], [run.key("three")]])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 3))
    }

    @Test func olderRecordsAreReadFiftyAtATimeAndWhatWasReadIsKept() async throws {
        let run = try ArchiveFixture(files: (0..<120).map { ("f\($0)", ["a"]) })
        run.answer = { _, _ throws(GooglePhotosError) in throw .network("offline") }
        await run.archive()
        #expect(run.calls.map(\.keys.count) == [50])
        #expect(run.states["p"]?.uploaded.values.filter { $0.sha1 != nil }.count == 50)
        run.answer = { _, _ throws(GooglePhotosError) in }
        let outcome = await run.archive()
        #expect(run.calls.map(\.keys.count) == [50, 50, 50, 20])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 120))
    }

    @Test func aFileGoneWithNoHashIsCountedOnceAndNotTriedAgain() async throws {
        let run = try ArchiveFixture()
        try run.delete("one")
        try run.forget("two")
        let first = await run.archive()
        #expect(first == WhatsAppArchive.Outcome(archived: 1, unarchivable: 2))
        let again = await run.archive()
        #expect(again == WhatsAppArchive.Outcome())
        #expect(run.calls.map(\.keys) == [[run.key("three")]])
    }

    /// A file that would not open is missing from the read, not from WhatsApp.
    @Test func aReadThatCouldNotOpenEverythingWritesNothingOff() async throws {
        let run = try ArchiveFixture()
        try run.forget("two")
        run.complete = false
        let outcome = await run.archive()
        #expect(outcome == WhatsAppArchive.Outcome(archived: 2, failed: 1))
        #expect(run.states["p"]?.uploaded.values.allSatisfy { $0.unarchivable == nil } == true)
    }

    @Test func theHashReadForAnOlderRecordIsComparedWithPhotosRecords() async throws {
        let run = try ArchiveFixture()
        run.states["p"]?.recordUpload(assetID: "8F0C/L0/001", mediaKey: "other", existing: false, sha1: run.sha1("one"))
        let outcome = await run.archive()
        #expect(run.calls.map(\.keys) == [[run.key("two")], [run.key("three")]])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 2))
    }

    private func eight() throws -> ArchiveFixture {
        let run = try ArchiveFixture(files: (0..<8).map { ("f\($0)", ["a"]) })
        run.keepHashes()
        return run
    }

    @Test func aRefusedItemIsFoundByHalvingAndNotAskedForAgainThisWeek() async throws {
        let run = try eight()
        run.refuse(["f2"])
        let first = await run.archive(now: Date(timeIntervalSince1970: 0))
        #expect(first == WhatsAppArchive.Outcome(archived: 7, refused: 1))
        #expect(run.archived("p") == ["f0", "f1", "f3", "f4", "f5", "f6", "f7"])
        let calls = run.calls.count
        let soon = await run.archive(now: Date(timeIntervalSince1970: 6 * 86_400))
        #expect(soon == WhatsAppArchive.Outcome())
        #expect(run.calls.count == calls)
        run.answer = { _, _ throws(GooglePhotosError) in }
        let later = await run.archive(now: Date(timeIntervalSince1970: 7 * 86_400))
        #expect(later == WhatsAppArchive.Outcome(archived: 1))
    }

    /// The batch, both halves and three single keys: then it is not about a key.
    @Test func whenEveryKeyIsRefusedNothingIsWrittenOff() async throws {
        let run = try eight()
        run.refuse((0..<8).map { "f\($0)" })
        let outcome = await run.archive()
        #expect(run.calls.map(\.keys.count) == [8, 4, 4, 1, 1, 1])
        #expect(outcome == WhatsAppArchive.Outcome(failed: 8))
        #expect(run.states["p"]?.uploaded.values.allSatisfy { $0.archiveRefused == nil } == true)
    }

    @Test func halvesThatAreBothRefusedForTheirOwnKeyAreStillSettled() async throws {
        let run = try eight()
        run.refuse(["f1", "f6"])
        let outcome = await run.archive()
        #expect(outcome == WhatsAppArchive.Outcome(archived: 6, refused: 2))
    }

    @Test func aServerInTroubleIsNotARefusal() async throws {
        let run = try eight()
        run.answer = { _, _ throws(GooglePhotosError) in throw .http(status: 503, message: "later") }
        let outcome = await run.archive()
        #expect(run.calls.count == 1)
        #expect(outcome == WhatsAppArchive.Outcome(failed: 8))
    }

    @Test func pauseDuringHalvingAsksNothingMore() async throws {
        let run = try eight()
        run.answer = { _, _ throws(GooglePhotosError) in
            run.isHalting = true
            throw .http(status: 400, message: "no")
        }
        let outcome = await run.archive()
        #expect(run.calls.count == 1)
        #expect(outcome == WhatsAppArchive.Outcome())
    }

    /// A refusal of everything is not about an item: six calls a batch, and
    /// the next batch would be refused the same.
    @Test func twoWhollyRefusedBatchesEndTheAccountsAttempt() async throws {
        let run = try ArchiveFixture(files: (0..<150).map { ("f\($0)", ["a"]) })
        run.answer = { _, _ throws(GooglePhotosError) in throw .http(status: 400, message: "no") }
        let outcome = await run.archive()
        #expect(run.calls.count == 12)
        #expect(outcome == WhatsAppArchive.Outcome(failed: 150))
    }

    @Test func oneItemRefusedIsMarkedOnlyWhenACallWentThrough() async throws {
        let alone = try ArchiveFixture(files: [("bad", ["a"])])
        alone.refuse(["bad"])
        let refused = await alone.archive()
        #expect(refused == WhatsAppArchive.Outcome(failed: 1))
        #expect(alone.states["p"]?.uploaded.values.allSatisfy { $0.archiveRefused == nil } == true)
        // Refused first, something else goes through after it.
        let run = try ArchiveFixture(files: [("bad", ["a"]), ("good", ["b"])])
        run.refuse(["bad"])
        let outcome = await run.archive()
        #expect(outcome == WhatsAppArchive.Outcome(archived: 1, refused: 1))
        #expect(run.states["p"]?.uploaded[run.id("bad")]?.archiveRefused != nil)
    }

    @Test func bothItemsOfATwoItemChatAreMarkedWhenACallWentThrough() async throws {
        let run = try ArchiveFixture(files: [("bad", ["a"]), ("worse", ["a"]), ("good", ["b"])])
        run.refuse(["bad", "worse"])
        let outcome = await run.archive()
        #expect(outcome == WhatsAppArchive.Outcome(archived: 1, refused: 2))
    }

    /// A missing file would be written off if the chat's records were read.
    @Test func aChatTurnedOffMidStepIsLeftAndItsFilesNotLookedAt() async throws {
        let run = try ArchiveFixture(files: [("one", ["a"]), ("two", ["b"])])
        try run.delete("two")
        run.answer = { _, _ throws(GooglePhotosError) in run.on = ["a"] }
        let outcome = await run.archive()
        #expect(run.calls.map(\.keys) == [[run.key("one")]])
        #expect(outcome == WhatsAppArchive.Outcome(archived: 1))
        #expect(run.states["p"]?.uploaded[run.id("two")]?.unarchivable == nil)
    }

    @Test func aLargeChatGoesInCallsOfFiveHundred() async throws {
        let run = try ArchiveFixture(files: (0..<1_100).map { ("f\($0)", ["a"]) })
        run.keepHashes()
        let outcome = await run.archive()
        #expect(run.calls.map(\.keys.count) == [500, 500, 100])
        #expect(outcome.archived == 1_100)
    }
}

/// Files "one" (chat a), "two" (chats a and b) and "three" (chat b), uploaded
/// and in their albums on every account.
@MainActor final class ArchiveFixture {
    private let folder: URL
    private var items: [String: WhatsAppMediaItem] = [:]
    private var names: [String] = []
    private let accounts: [String]
    var states: [String: BackupState] = [:]
    var isOn = true
    var isHalting = false
    var on: Set<String> = ["a", "b"]
    var held: Set<String> = []
    var whileAskingHold: @MainActor () -> Void = {}
    var complete = true
    /// Every archive request, in order.
    private(set) var calls: [(account: String, keys: [String])] = []
    /// What Google says to a request; runs after it is noted.
    var answer: @MainActor (String, [String]) throws(GooglePhotosError) -> Void = { _, _ in }

    init(accounts: [String] = ["p"], files: [(String, [String])] = [("one", ["a"]), ("two", ["a", "b"]), ("three", ["b"])]) throws {
        self.accounts = accounts
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("wa-archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (position, (name, chats)) in files.enumerated() {
            let url = folder.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            let hash = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
            // Newest first in an album, so the order here is the order sent.
            items[name] = WhatsAppMediaItem(id: "whatsapp:\(hash)", url: url, kind: .photo,
                                            date: Date(timeIntervalSince1970: Double(1_000_000 - position)),
                                            modified: Date(), bytes: Int64(name.utf8.count), chatKeys: Set(chats))
            names.append(name)
        }
        for account in accounts {
            var state = BackupState()
            for name in names { state.recordUpload(assetID: id(name), mediaKey: "key-\(name)", existing: false) }
            for snapshot in source.albums(on: ["a", "b"]) {
                state.recordAlbum(snapshot.id, googleAlbumID: snapshot.title, added: snapshot.assetIDs, members: snapshot.assetIDs)
            }
            states[account] = state
        }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var source: WhatsAppSource {
        WhatsAppSource(chats: ["a", "b"].map {
            WhatsAppChat(key: $0, name: nil, albumTitle: $0.uppercased(), photos: 0, videos: 0, skipped: WhatsAppSkips())
        }, items: names.filter { !forgotten.contains($0) }.compactMap { items[$0] }, isComplete: complete)
    }

    private var forgotten: Set<String> = []

    /// Records as this build writes them, with the SHA-1 of what was sent.
    func keepHashes() {
        for account in accounts {
            for name in names { states[account]?.uploaded[id(name)]?.sha1 = sha1(name) }
        }
    }

    func delete(_ name: String) throws { try FileManager.default.removeItem(at: url(name)) }

    /// Deleted from WhatsApp before the folder was read.
    func forget(_ name: String) throws {
        try delete(name)
        forgotten.insert(name)
    }

    func id(_ name: String) -> String { items[name]!.id }
    func url(_ name: String) -> URL { items[name]!.url }
    func album(_ chat: String) -> String { WhatsAppBackup.albumID(for: chat) }
    func sha1(_ name: String) -> Data { Data(Insecure.SHA1.hash(data: Data(name.utf8))) }
    func key(_ name: String) -> String { WhatsAppArchive.dedupKey(sha1: sha1(name)) }

    /// Names the account has recorded as archived, in file order.
    func archived(_ account: String) -> [String] {
        names.filter { states[account]?.uploaded[id($0)]?.archived == true }
    }

    var host: WhatsAppArchiveHost {
        WhatsAppArchiveHost(
            isOn: { self.isOn },
            isHalting: { self.isHalting },
            isHeld: {
                self.whileAskingHold()
                return self.held.contains($0)
            },
            chatsOn: { self.on },
            record: { self.states[$0] ?? BackupState() },
            keep: { account, change in
                var state = self.states[account] ?? BackupState()
                change(&state)
                self.states[account] = state
            },
            archive: { account, keys throws(GooglePhotosError) in
                self.calls.append((account, keys))
                try self.answer(account, keys)
            })
    }

    @discardableResult
    func archive(photos: Set<Data> = [], now: Date = Date()) async -> WhatsAppArchive.Outcome {
        await WhatsAppArchive.run(accounts: accounts, source: source, photos: photos, now: now, host: host)
    }

    /// Google refuses any call that carries one of these files.
    func refuse(_ refused: [String]) {
        let keys = Set(refused.map(key))
        answer = { _, sent throws(GooglePhotosError) in
            if !keys.isDisjoint(with: sent) { throw .http(status: 400, message: "no") }
        }
    }
}
