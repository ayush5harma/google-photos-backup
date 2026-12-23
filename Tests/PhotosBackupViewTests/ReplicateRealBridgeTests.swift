import Foundation
@testable import PhotosBackup
import PhotosBackupCore
import XCTest

/// Replicate end to end: the real ReplicateController (its request
/// sequencing, plan reading and verification) driving the production
/// ProcessReplicateBridge, which launches the real Bridge/gpmc_bridge.py and
/// Bridge/replicate.py as one child per request, against Tests/E2E/fake_gpmc
/// with two fake accounts. The layer NOT covered is AppModel: the host is a
/// stand-in, because AppModel reads the keychain and the app's support
/// folder. Nothing here reaches Google.
@MainActor
final class ReplicateRealBridgeTests: XCTestCase {
    private static let referenceAuth = "androidId=abc&Email=ref%40example.com&lang=en_US&Token=aas_et%2Ffake-ref"
    private static let targetAuth = "androidId=abc&Email=dst%40example.com&lang=en_US&Token=aas_et%2Ffake-dst"

    private var fake: FakeRuntime!
    private var store: ReplicateStore!
    private var host: StubHost!
    private var bridge: RecordingBridge!
    private var controller: ReplicateController!

    private let reference = account("ref@example.com")
    private let target = account("dst@example.com")

    private static func account(_ email: String) -> BackupAccount {
        BackupAccount(id: GoogleSignIn.normalizedEmail(email), email: email, stateFile: "x.json", addedAt: Date(timeIntervalSince1970: 0),
                      storageChecked: true)
    }

    override func setUp() async throws {
        fake = try FakeRuntime()
        // page_size 3 makes the library read several pages, as a real account does.
        try fake.given(["per_account": true, "page_size": 3])
        store = ReplicateStore(supportDirectory: fake.root.appendingPathComponent("support", isDirectory: true))
        host = StubHost(accounts: [reference, target], credentials: [reference.id: Self.referenceAuth, target.id: Self.targetAuth])
        host.threads = 3
        bridge = RecordingBridge(ProcessReplicateBridge(workDirectory: fake.logs, log: fake.log, runtime: fake.runtime))
        controller = ReplicateController(host: host, store: store, bridge: bridge)
        try await seed()
    }

    override func tearDown() async throws {
        fake.remove()
    }

    // MARK: - Seeding

    private func upload(_ auth: String, _ names: [String], album: String? = nil) async throws {
        let items = try names.map { try fake.stage($0) }
        let process = BridgeProcess()
        var failed = 0
        let code = try await process.run(.upload(auth, items: items, quality: .original, threads: 2, album: album.map { AlbumTarget(name: $0, splitMissing: true) }),
                                         runtime: fake.runtime, workDirectory: fake.logs, log: fake.log) { event in
            if case let .itemFailed(_, message, _) = event { XCTFail("seed upload failed: \(message)"); failed += 1 }
        }
        XCTAssertEqual(code, 0)
        XCTAssertEqual(failed, 0)
    }

    /// Reference: a, b, c in the album Trip, b archived, c a favourite. Target: a only.
    private func seed() async throws {
        try await upload(Self.referenceAuth, ["a.jpg", "b.jpg", "c.jpg"], album: "Trip")
        try await upload(Self.targetAuth, ["a.jpg"])
        try editLedger { accounts in
            self.setFlags(&accounts, "ref@example.com", name: "b.jpg", ["archived": 1])
            self.setFlags(&accounts, "ref@example.com", name: "c.jpg", ["favourite": 1])
        }
    }

    private func editLedger(_ change: (inout [String: Any]) -> Void) throws {
        var ledger = try fake.ledger()
        var accounts = ledger["accounts"] as? [String: Any] ?? [:]
        change(&accounts)
        ledger["accounts"] = accounts
        try JSONSerialization.data(withJSONObject: ledger).write(to: fake.ledgerURL)
    }

    private func setFlags(_ accounts: inout [String: Any], _ email: String, name: String, _ flags: [String: Int]) {
        var space = accounts[email] as? [String: Any] ?? [:]
        var items = space["items"] as? [String: Any] ?? [:]
        for (sha1, value) in items {
            guard var item = value as? [String: Any], item["name"] as? String == name else { continue }
            for (key, flag) in flags { item[key] = flag }
            items[sha1] = item
        }
        space["items"] = items
        accounts[email] = space
    }

    /// What the fake says the account holds: name -> its flags.
    private func held(_ email: String) throws -> [String: (archived: Bool, favourite: Bool, trash: Bool)] {
        let accounts = try XCTUnwrap(fake.ledger()["accounts"] as? [String: Any])
        let space = try XCTUnwrap(accounts[email] as? [String: Any])
        let items = try XCTUnwrap(space["items"] as? [String: [String: Any]])
        var result: [String: (Bool, Bool, Bool)] = [:]
        for item in items.values {
            // The fake keeps a time, not 1, for a trashed item.
            func flag(_ key: String) -> Bool { ((item[key] as? NSNumber)?.doubleValue ?? 0) != 0 }
            result[item["name"] as? String ?? "?"] = (flag("archived"), flag("favourite"), flag("trash"))
        }
        return result
    }

    private func albums(_ email: String) throws -> [String: Set<String>] {
        let accounts = try XCTUnwrap(fake.ledger()["accounts"] as? [String: Any])
        let space = try XCTUnwrap(accounts[email] as? [String: Any])
        let items = try XCTUnwrap(space["items"] as? [String: [String: Any]])
        let media = try XCTUnwrap(space["media"] as? [String: String])
        let names = Dictionary(uniqueKeysWithValues: media.compactMap { sha1, key in (items[sha1]?["name"] as? String).map { (key, $0) } })
        var result: [String: Set<String>] = [:]
        for album in (space["albums"] as? [String: [String: Any]] ?? [:]).values {
            let keys = album["media_keys"] as? [String] ?? []
            result[album["name"] as? String ?? "?", default: []].formUnion(keys.compactMap { names[$0] })
        }
        return result
    }


    /// Takes an item out of an account the way Google deleting it would: the
    /// item, its media key and its album entries. Returns what restore needs.
    private func dropItem(_ email: String, name: String) throws -> (sha1: String, item: [String: Any], key: String) {
        var saved: (String, [String: Any], String)?
        try editLedger { accounts in
            var space = accounts[email] as? [String: Any] ?? [:]
            var items = space["items"] as? [String: Any] ?? [:]
            var media = space["media"] as? [String: String] ?? [:]
            guard let (sha1, value) = items.first(where: { ($0.value as? [String: Any])?["name"] as? String == name }),
                  let item = value as? [String: Any], let key = media[sha1] else { return }
            saved = (sha1, item, key)
            items[sha1] = nil
            media[sha1] = nil
            var albums = space["albums"] as? [String: [String: Any]] ?? [:]
            for id in Array(albums.keys) {
                let kept = (albums[id]?["media_keys"] as? [String] ?? []).filter { $0 != key }
                albums[id]?["media_keys"] = kept
            }
            space["items"] = items
            space["media"] = media
            space["albums"] = albums
            accounts[email] = space
        }
        return try XCTUnwrap(saved, "\(name) is not in \(email)")
    }

    private func restoreItem(_ email: String, _ saved: (sha1: String, item: [String: Any], key: String)) throws {
        try editLedger { accounts in
            var space = accounts[email] as? [String: Any] ?? [:]
            var items = space["items"] as? [String: Any] ?? [:]
            var media = space["media"] as? [String: String] ?? [:]
            items[saved.sha1] = saved.item
            media[saved.sha1] = saved.key
            space["items"] = items
            space["media"] = media
            accounts[email] = space
        }
    }

    /// An album whose title is not text: the bridge counts it as undecoded and the read is incomplete.
    private func garbleAlbumTitles(_ email: String) throws {
        try editLedger { accounts in
            var space = accounts[email] as? [String: Any] ?? [:]
            var albums = space["albums"] as? [String: [String: Any]] ?? [:]
            for id in albums.keys { albums[id]?["name"] = 7 }
            space["albums"] = albums
            accounts[email] = space
        }
    }

    private func authCalls() throws -> Int {
        ((try fake.ledger()["counters"] as? [String: Any])?["auth"] as? Int) ?? 0
    }

    /// Previews and replicates once, so the target holds a, b, c and a ledger exists.
    private func firstRun() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")
    }

    private func events<T>(_ command: String, _ pick: (BridgeEvent) -> T?) -> [T] {
        bridge.log.filter { $0.0 == command }.flatMap { $0.1 }.compactMap(pick)
    }

    // MARK: - Tests

    func testPreviewReplicateAndTheReadBackAgainstTheRealBridge() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .planned, controller.notice ?? "")

        // The plan shown before anything runs: b and c to copy, Trip to create with all three, one archive, one favourite.
        let plan = try XCTUnwrap(controller.plans[target.id])
        XCTAssertEqual(plan.summary.copy, 2)
        XCTAssertEqual(plan.summary.albumsCreate, 1)
        XCTAssertEqual(plan.summary.albumAdds, 3)
        XCTAssertEqual(plan.summary.archive, 1)
        XCTAssertEqual(plan.summary.favourite, 1)
        XCTAssertEqual(plan.summary.trash, 0)
        XCTAssertFalse(plan.alarm)
        // The album titles the owner reads before running, from the real plan file; nothing is held back.
        XCTAssertEqual(plan.albumsToCreate, [ReplicatePlanAlbum(title: "Trip", creates: true, adds: 3)])
        XCTAssertEqual(plan.albumsToFill, [])
        XCTAssertFalse(plan.albumsUnlisted)
        XCTAssertTrue(plan.held.isEmpty)
        XCTAssertEqual(controller.reads[reference.id]?.locked, 0)
        XCTAssertEqual(controller.reads[reference.id]?.undecoded, 0)
        XCTAssertEqual(controller.reads[reference.id]?.items, 3)
        XCTAssertEqual(controller.reads[reference.id]?.complete, true)
        XCTAssertEqual(controller.reads[reference.id]?.unhashed, 0)
        XCTAssertEqual(controller.reads[target.id]?.items, 1)
        // The snapshot read several pages (page size 3 and the album entries).
        XCTAssertFalse(events("snapshot") { event -> (Int, Int)? in if case let .snapshotProgress(pages, items) = event { (pages, items) } else { nil } }.isEmpty)

        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")

        // The requests the real controller sent, in order.
        XCTAssertEqual(bridge.log.map(\.0), ["snapshot", "snapshot", "replicate-plan", "replicate-apply", "snapshot", "replicate-plan"])
        // The events the real bridge answered with.
        let done = events("replicate-apply") { event -> ReplicateTotals? in if case let .replicateDone(totals) = event { totals } else { nil } }
        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(done.first?.copied, 2)
        XCTAssertEqual(done.first?.failed, 0)
        XCTAssertEqual(done.first?.albumsCreated, 1)
        XCTAssertEqual(done.first?.archived, 1)
        XCTAssertEqual(done.first?.favourited, 1)
        XCTAssertEqual(done.first?.albumsFailed, 0)
        let copiedNames = events("replicate-apply") { event -> String? in if case let .replicateItem(dedup, _, false) = event { dedup } else { nil } }
        XCTAssertEqual(copiedNames.count, 2)
        XCTAssertFalse(events("replicate-apply") { event -> Int? in if case .replicateProgress = event { 0 } else { nil } }.isEmpty, "progress events reached the page")

        // The read-back plan is empty, and Rule 1 holds: nothing counts against storage.
        let result = try XCTUnwrap(controller.results[target.id])
        XCTAssertEqual(result.left, ReplicatePlanSummary())
        XCTAssertEqual(result.charge?.found, 2)
        XCTAssertEqual(result.charge?.bytes, 0)

        // What the fake says the target holds now.
        let target = try held("dst@example.com")
        XCTAssertEqual(Set(target.keys), ["a.jpg", "b.jpg", "c.jpg"])
        XCTAssertEqual(target["b.jpg"]?.archived, true)
        XCTAssertEqual(target["c.jpg"]?.favourite, true)
        XCTAssertEqual(target["a.jpg"]?.archived, false)
        XCTAssertEqual(try albums("dst@example.com"), ["Trip": ["a.jpg", "b.jpg", "c.jpg"]])
        let uploads = fake.uploads.filter { $0["status"] as? String == "uploaded" && $0["account"] as? String == "dst@example.com" }
        XCTAssertEqual(uploads.count, 3, "the seeded a.jpg and the two copies")
        for upload in uploads { XCTAssertEqual(upload["use_quota"] as? Bool, false); XCTAssertEqual(upload["quality"] as? String, "original") }

        // The run's files are gone; credentials never reached the timeline.
        XCTAssertFalse(store.hasRunFiles)
        for line in host.logged.map(\.message) {
            for secret in ["fake-ref", "fake-dst", "Token=", "a.jpg", "Trip", "ref@example.com", "dst@example.com"] {
                XCTAssertFalse(line.contains(secret), "\(secret) in: \(line)")
            }
        }
    }

    /// Google's 429 on a download, as the real bridge reports it (exit 6 and a
    /// fatal of kind rate_limit), then the hold, the read, the plan and a try
    /// with fewer threads once Google answers again.
    func testARateLimitedDownloadIsHeldAndRetriedWithHalfTheThreads() async throws {
        let clock = ReplicateControllerTests.FakeClock()
        controller = ReplicateController(host: host, store: store, bridge: bridge, now: { clock.date }, sleep: { await clock.sleep($0) })
        host.threads = 4
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .planned, controller.notice ?? "")

        try fake.given(["per_account": true, "page_size": 3, "download_error": "429"])
        // Google lets the downloads through again while the app waits.
        clock.onSleep = { [fake] in try? fake?.given(["per_account": true, "page_size": 3]) }
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")

        XCTAssertEqual(bridge.log.map(\.0), ["snapshot", "snapshot", "replicate-plan",
                                             "replicate-apply", "snapshot", "replicate-plan", "replicate-apply", "snapshot", "replicate-plan"])
        XCTAssertEqual(bridge.threadCounts, [4, 2])
        let fatals = events("replicate-apply") { event -> FatalKind? in if case let .fatal(kind, _) = event { kind } else { nil } }
        XCTAssertEqual(fatals, [.rateLimit])
        XCTAssertEqual(clock.slept.reduce(0, +), 60, accuracy: 0.001)
        // The retry finished the job: the target holds everything, and the read-back plan is empty.
        XCTAssertEqual(controller.results[target.id]?.left, ReplicatePlanSummary())
        XCTAssertEqual(controller.results[target.id]?.totals.copied, 2)
        XCTAssertEqual(Set(try held("dst@example.com").keys), ["a.jpg", "b.jpg", "c.jpg"])
        XCTAssertEqual(try albums("dst@example.com"), ["Trip": ["a.jpg", "b.jpg", "c.jpg"]])
    }

    /// What the files a run leaves behind hold: the ledger is the one that stays,
    /// so no address of an account (not even in a hash input) is in it, and every
    /// file is private to the owner.
    func testTheLedgerThatStaysHoldsNoAddressAndIsPrivate() async throws {
        try await firstRun()
        let ledger = store.ledgerURL(reference: reference.id, target: target.id)
        let raw = try String(contentsOf: ledger, encoding: .utf8)
        // The fake gpmc makes album ids out of the account's address ("fake-album-ref@example.com-1");
        // Google's are opaque. The bridge records an id as it is given one, so those ids are set aside
        // and everything else must be free of an address: the two sides are hashed ids.
        let text = raw.replacingOccurrences(of: #"(aid-)?fake-album-[^"]*"#, with: "ALBUM-ID", options: .regularExpression)
        XCTAssertFalse(text.contains("example.com"), "an address is in the ledger")
        XCTAssertFalse(text.contains("ref@"), "an address is in the ledger")
        XCTAssertFalse(text.contains("dst@"), "an address is in the ledger")
        XCTAssertFalse(raw.contains("fake-ref") || raw.contains("fake-dst"), "a credential is in the ledger")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual((json["source_account"] as? String)?.count, 16)
        XCTAssertEqual((json["target_account"] as? String)?.count, 16)
        let attributes = try FileManager.default.attributesOfItem(atPath: ledger.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: store.directory.path)[.posixPermissions] as? Int, 0o700)
        // The file's name is a hash of the pair, never an address.
        XCTAssertFalse(ledger.lastPathComponent.contains("@"))
        // Titles are in it, by design: it is what tells "the reference dropped this" from "the target has extra".
        XCTAssertTrue(text.contains("Trip"))
    }

    /// One Stop through the real child: SIGTERM ends the copy at a file boundary,
    /// the bridge says `stopped`, and the controller sends nothing after it (no
    /// verification read, no second target).
    func testAStopEndsTheRealBridgeAndNothingFollowsIt() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .planned, controller.notice ?? "")
        // Each file takes eight seconds (both are fetched at once), so the copy is certainly still going when Stop arrives.
        try fake.given(["per_account": true, "page_size": 3, "delay": 8.0])
        controller.replicate()
        for _ in 0..<400 where bridge.threadCounts.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(bridge.threadCounts.count, 1)
        try await Task.sleep(for: .milliseconds(1_500))
        let started = Date()
        controller.stop()
        await controller.waitUntilIdle()
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "the child ended on SIGTERM rather than finishing the copy")

        XCTAssertEqual(controller.state.phase, .failed(.stopped))
        XCTAssertEqual(bridge.log.last?.0, "replicate-apply", "no read or plan follows a Stop")
        let stopped = events("replicate-apply") { event -> Bool? in if case .stopped = event { true } else { nil } }
        XCTAssertEqual(stopped, [true])
        XCTAssertFalse(store.hasRunFiles)
        XCTAssertTrue(controller.canPreview)
    }

    /// An album Google refuses is reported and counted, the run goes on, and
    /// the read-back plan says the album still needs filling.
    func testAnAlbumGoogleRefusesIsCountedAndTheRunGoesOn() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        try fake.given(["per_account": true, "page_size": 3, "album_error": "400 Client Error: Bad Request for url: https://photos.example/albums"])
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")
        let result = try XCTUnwrap(controller.results[target.id])
        XCTAssertEqual(result.totals.albumsFailed, 1)
        XCTAssertEqual(result.totals.copied, 2, "the photos were copied anyway")
        XCTAssertEqual(result.failedAlbums.map(\.title), ["Trip"])
        XCTAssertEqual(result.left?.albumsCreate, 1, "the album is still to do")
        XCTAssertEqual(try held("dst@example.com").keys.sorted(), ["a.jpg", "b.jpg", "c.jpg"])
        XCTAssertEqual(try held("dst@example.com")["b.jpg"]?.archived, true, "archive and favourites still ran")
        XCTAssertFalse(host.logged.contains { $0.message.contains("Trip") })
    }

    // MARK: - What the review asked to see in the real bridge

    func testALockedFolderItemOfTheReferenceIsCountedAndNeverCopied() async throws {
        try editLedger { self.setFlags(&$0, "ref@example.com", name: "b.jpg", ["locked": 1]) }
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .planned, controller.notice ?? "")
        XCTAssertEqual(controller.reads[reference.id]?.locked, 1, "the page shows the locked count")
        XCTAssertEqual(controller.plans[target.id]?.skipped.locked, 1)
        XCTAssertEqual(controller.plans[target.id]?.summary.copy, 1, "only c.jpg: a.jpg is there, b.jpg is locked")
        XCTAssertEqual(controller.plans[target.id]?.summary.archive, 0, "b.jpg was the archived one")

        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")
        XCTAssertEqual(Set(try held("dst@example.com").keys), ["a.jpg", "c.jpg"], "the fake's target does not hold the locked item")
        XCTAssertEqual(try albums("dst@example.com"), ["Trip": ["a.jpg", "c.jpg"]])
        XCTAssertEqual(controller.results[target.id]?.left, ReplicatePlanSummary(), "nothing is left to do")
    }

    func testAnUndecodableReferenceReadProposesNoRemovalsAndTrashesNothing() async throws {
        try await firstRun()
        // The reference drops c.jpg, and the owner confirms that removal in a complete preview.
        try editLedger { self.setFlags(&$0, "ref@example.com", name: "c.jpg", ["trash": 1]) }
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[target.id]?.removals.trash.map(\.name), ["c.jpg"])
        controller.confirmRemovals(for: target.id)
        XCTAssertTrue(controller.removalsConfirmed(for: target.id))

        // Then the reference cannot be read completely, and there is new work so a run is possible.
        try garbleAlbumTitles("ref@example.com")
        try await upload(Self.referenceAuth, ["d.jpg"])
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .planned, controller.notice ?? "")
        XCTAssertEqual(controller.reads[reference.id]?.complete, false)
        XCTAssertGreaterThan(controller.reads[reference.id]?.undecoded ?? 0, 0)
        let plan = try XCTUnwrap(controller.plans[target.id])
        XCTAssertEqual(plan.held.removals, .sourceIncomplete, "the removals block says why none is proposed")
        XCTAssertEqual(plan.summary.trash, 0)
        XCTAssertEqual(plan.removalCount, 0)
        XCTAssertFalse(plan.alarm, "an incomplete read is no longer an alarm, removals are simply not planned")
        XCTAssertFalse(controller.removalsConfirmed(for: target.id), "the earlier confirmation did not survive a new preview")
        controller.confirmRemovals(for: target.id)
        XCTAssertFalse(controller.removalsConfirmed(for: target.id), "and there is nothing to confirm")

        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")
        XCTAssertEqual(bridge.confirmFlags.last, false)
        XCTAssertEqual(controller.results[target.id]?.totals.trashed, 0)
        let flags = try held("dst@example.com")
        XCTAssertEqual(flags["c.jpg"]?.trash, false, "nothing was trashed")
        XCTAssertNotNil(flags["d.jpg"], "the new photo was copied")
    }

    func testAPlanMadeForAnotherTargetIsRefusedAndNothingChanges() async throws {
        let other = Self.account("oth@example.com")
        try await upload("androidId=abc&Email=oth%40example.com&lang=en_US&Token=aas_et%2Ffake-oth", ["z.jpg"])
        host.accounts = [reference, target, other]
        host.credentials[other.id] = "androidId=abc&Email=oth%40example.com&lang=en_US&Token=aas_et%2Ffake-oth"
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .planned, controller.notice ?? "")

        // The two plan files swap places: the first apply is for dst with the plan made for oth.
        let first = store.planURL(target: target.id), second = store.planURL(target: other.id)
        let firstData = try Data(contentsOf: first), secondData = try Data(contentsOf: second)
        try secondData.write(to: first)
        try firstData.write(to: second)
        let authBefore = try authCalls()
        let uploadsBefore = fake.uploads.count

        controller.replicate()
        await controller.waitUntilIdle()
        guard case let .failed(.message(text)) = controller.state.phase else { return XCTFail("\(controller.state.phase)") }
        XCTAssertTrue(text.contains("Preview again"), text)
        XCTAssertEqual(bridge.log.filter { $0.0 == "replicate-apply" }.count, 1, "the run ended at the first refusal")
        XCTAssertEqual(try authCalls(), authBefore, "refused before any sign-in")
        XCTAssertEqual(fake.uploads.count, uploadsBefore)
        XCTAssertEqual(Set(try held("dst@example.com").keys), ["a.jpg"], "the target is unchanged")
        XCTAssertEqual(Set(try held("oth@example.com").keys), ["z.jpg"])
        XCTAssertTrue(controller.canPreview)
    }

    func testAConfirmedRemovalTheReferenceStillHoldsIsNotTrashedAndStaysPending() async throws {
        try await firstRun()
        // The reference's read no longer shows c.jpg, and the owner confirms its removal.
        let saved = try dropItem("ref@example.com", name: "c.jpg")
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[target.id]?.removals.trash.map(\.name), ["c.jpg"])
        controller.confirmRemovals(for: target.id)

        // But the reference does hold it when the bridge asks, just before the trash.
        try restoreItem("ref@example.com", saved)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")
        XCTAssertEqual(bridge.confirmFlags.last, true)
        let result = try XCTUnwrap(controller.results[target.id])
        XCTAssertEqual(result.totals.trashed, 0)
        XCTAssertEqual(result.totals.removalsStillInReference, 1)
        XCTAssertEqual(try held("dst@example.com")["c.jpg"]?.trash, false)
        XCTAssertEqual(result.left?.trash, 1, "still pending in the read-back plan")

        // The next preview reads the reference again: it holds c.jpg, so nothing is proposed.
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[target.id]?.removals.trash, [])
    }

    func testAnUnconfirmedRemovalLeavesTheItemAndAConfirmedOneTrashesIt() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")

        // The reference now drops c.jpg (into its trash).
        try editLedger { self.setFlags(&$0, "ref@example.com", name: "c.jpg", ["trash": 1]) }

        // Not confirmed: the plan lists it, the run leaves it.
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[target.id]?.removals.trash.map(\.name), ["c.jpg"])
        XCTAssertEqual(controller.plans[target.id]?.summary.trash, 1)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")
        XCTAssertEqual(controller.results[target.id]?.removalsConfirmed, false)
        XCTAssertEqual(controller.results[target.id]?.totals.trashed, 0)
        XCTAssertGreaterThan(controller.results[target.id]?.totals.removalsUnconfirmed ?? 0, 0)
        XCTAssertEqual(try held("dst@example.com")["c.jpg"]?.trash, false)
        // It stays pending: the read-back plan still lists it, and so does the next preview.
        XCTAssertEqual(controller.results[target.id]?.left?.trash, 1)
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[target.id]?.removals.trash.map(\.name), ["c.jpg"], "proposed again")

        // Confirmed: the item goes to the target's trash, nothing else does.
        controller.confirmRemovals(for: target.id)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")
        XCTAssertEqual(controller.results[target.id]?.removalsConfirmed, true)
        XCTAssertEqual(controller.results[target.id]?.totals.trashed, 1)
        let flags = try held("dst@example.com")
        XCTAssertEqual(flags["c.jpg"]?.trash, true)
        XCTAssertEqual(flags["a.jpg"]?.trash, false)
        XCTAssertEqual(flags["b.jpg"]?.trash, false)
        XCTAssertEqual(controller.results[target.id]?.left, ReplicatePlanSummary())
        let applies = bridge.log.filter { $0.0 == "replicate-apply" }
        XCTAssertEqual(applies.count, 3)
        XCTAssertEqual(bridge.confirmFlags, [false, false, true])
    }

    /// The bridge only compares a plan with the snapshots it was made from, so
    /// a plan kept across a backup creates a second album of the same title.
    func testAPlanFromBeforeABackupCannotMakeASecondAlbum() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[target.id]?.albumsToCreate.map(\.title), ["Trip"])
        try await upload(Self.targetAuth, ["x.jpg"], album: "Trip")
        XCTAssertEqual(controller.notice, Self.stalePlan, "the upload itself discards the plan")
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try targetAlbumCount(named: "Trip"), 1)

        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[target.id]?.albumsToCreate, [])
        XCTAssertEqual(controller.plans[target.id]?.albumsTitleMatched.map(\.title), ["Trip"])
    }

    /// The target account removed and added again, then the reference gains a
    /// photo in the album. The record that stays holds no title.
    private func pairThenRemoveTarget() async throws -> String {
        try await firstRun()
        controller.forget(account: target.id)
        let record = try String(contentsOf: store.ledgerURL(reference: reference.id, target: target.id), encoding: .utf8)
        XCTAssertFalse(record.contains("Trip") || record.contains("\"title\""), "a title stayed")
        // Into the same album: an upload by album name makes another one in the fake.
        try await upload(Self.referenceAuth, ["d.jpg"])
        try editLedger { accounts in
            var space = accounts["ref@example.com"] as? [String: Any] ?? [:]
            let items = space["items"] as? [String: [String: Any]] ?? [:]
            let media = space["media"] as? [String: String] ?? [:]
            let sha1 = items.first { $0.value["name"] as? String == "d.jpg" }?.key ?? ""
            var albums = space["albums"] as? [String: [String: Any]] ?? [:]
            for id in Array(albums.keys) {
                let members = (albums[id]?["media_keys"] as? [String] ?? []) + [media[sha1] ?? ""]
                albums[id]?["media_keys"] = members
            }
            space["albums"] = albums
            accounts["ref@example.com"] = space
        }
        let accounts = try XCTUnwrap(fake.ledger()["accounts"] as? [String: Any])
        let space = try XCTUnwrap(accounts["dst@example.com"] as? [String: Any])
        return try XCTUnwrap((space["albums"] as? [String: [String: Any]])?.keys.first)
    }

    private func changeTargetAlbum(_ id: String, _ change: (inout [String: Any]) -> Void) throws {
        try editLedger { accounts in
            var space = accounts["dst@example.com"] as? [String: Any] ?? [:]
            var albums = space["albums"] as? [String: [String: Any]] ?? [:]
            var album = albums[id] ?? [:]
            change(&album)
            albums[id] = album
            space["albums"] = albums
            accounts["dst@example.com"] = space
        }
    }

    func testARemovedAccountsRenamedAlbumIsStillFilledAsPaired() async throws {
        let album = try await pairThenRemoveTarget()
        try changeTargetAlbum(album) { $0["name"] = "Trip 2019" }
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[target.id]?.albumsToCreate, [])
        XCTAssertEqual(controller.plans[target.id]?.albumsPaired.map(\.adds), [1])
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try targetAlbumCount(named: "Trip"), 0)
        XCTAssertEqual(try targetAlbumMembers(album).count, 4)
    }

    func testARemovedAccountsSinceSharedAlbumIsStillHeld() async throws {
        let album = try await pairThenRemoveTarget()
        // A photo of somebody else's makes the fake report the album as shared.
        _ = try makeTargetAlbum("scratch", foreign: true)
        try changeTargetAlbum(album) { $0["only"] = ["entry-foreign"] }
        try editLedger { accounts in
            var space = accounts["dst@example.com"] as? [String: Any] ?? [:]
            var albums = space["albums"] as? [String: Any] ?? [:]
            albums["own-scratch"] = nil
            space["albums"] = albums
            accounts["dst@example.com"] = space
        }
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[target.id]?.albumsToCreate, [])
        XCTAssertEqual(controller.plans[target.id]?.albumsHeldShared.map(\.title), ["Trip"])
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try targetAlbumCount(named: "Trip"), 1)
    }

    private static let stalePlan = "A backup ran since the preview. Preview again."

    /// A run's own door to Google: its accounts' serve sessions.
    private func send(_ request: BridgeRequest, on session: BridgeSession) async throws -> [BridgeEvent] {
        var events: [BridgeEvent] = []
        _ = try await session.run(request, runtime: fake.runtime, workDirectory: fake.logs, log: fake.log) { events.append($0) }
        return events
    }

    func testAnUploadOrAnAlbumAddThroughARunsSessionDiscardsThePlan() async throws {
        let session = BridgeSession()
        defer { session.close() }
        controller.preview()
        await controller.waitUntilIdle()
        let items = try [fake.stage("x.jpg")]
        let events = try await send(.upload(Self.targetAuth, items: items, quality: .original, threads: 1, album: nil), on: session)
        XCTAssertEqual(controller.state.phase, .idle)
        XCTAssertEqual(controller.notice, Self.stalePlan)

        let key = try XCTUnwrap(events.compactMap { if case let .item(_, mediaKey, _) = $0 { mediaKey } else { nil } }.first)
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .planned, controller.notice ?? "")
        _ = try await send(.addToAlbum(Self.targetAuth, mediaKeys: [key], album: AlbumTarget(name: "Later", splitMissing: true)), on: session)
        XCTAssertEqual(try targetAlbumCount(named: "Later"), 1)
        XCTAssertEqual(controller.state.phase, .idle)
        XCTAssertEqual(controller.notice, Self.stalePlan)
    }

    /// What a run that finds nothing to upload asks of the uploader, at most.
    func testRequestsThatWriteNothingLeaveThePlan() async throws {
        let session = BridgeSession()
        defer { session.close() }
        controller.preview()
        await controller.waitUntilIdle()
        _ = try await send(.checkAuth(Self.targetAuth), on: session)
        _ = try await BridgeProcess().run(.version, runtime: fake.runtime, workDirectory: fake.logs, log: fake.log) { _ in }
        XCTAssertEqual(controller.state.phase, .planned)
        XCTAssertNil(controller.notice)
    }

    // MARK: - Albums matched by title

    /// An album of the target's own, made outside Replicate: named `name`,
    /// holding a.jpg and, when `foreign`, a photo of somebody else's (a member
    /// with no item of the account's own, which is how the bridge tells shared).
    private func makeTargetAlbum(_ name: String, foreign: Bool) throws -> String {
        let id = "own-\(name.lowercased())"
        try editLedger { accounts in
            var space = accounts["dst@example.com"] as? [String: Any] ?? [:]
            let items = space["items"] as? [String: [String: Any]] ?? [:]
            var media = space["media"] as? [String: String] ?? [:]
            let sha1 = items.first { $0.value["name"] as? String == "a.jpg" }?.key ?? ""
            var album: [String: Any] = ["name": name, "media_keys": [media[sha1] ?? ""]]
            if foreign {
                let blob = Data("somebody else's photo".utf8)
                var only = space["only"] as? [String: Any] ?? [:]
                only["entry-foreign"] = ["sha1": "f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0", "name": "theirs.jpg", "size": blob.count,
                                         "time": 1_700_000_000_000, "data": blob.base64EncodedString()]
                space["only"] = only
                album["only"] = ["entry-foreign"]
            }
            var albums = space["albums"] as? [String: Any] ?? [:]
            albums[id] = album
            space["albums"] = albums
            accounts["dst@example.com"] = space
        }
        return id
    }

    private func targetAlbumMembers(_ id: String) throws -> [String] {
        let accounts = try XCTUnwrap(fake.ledger()["accounts"] as? [String: Any])
        let space = try XCTUnwrap(accounts["dst@example.com"] as? [String: Any])
        let album = try XCTUnwrap((space["albums"] as? [String: [String: Any]])?[id])
        return (album["media_keys"] as? [String] ?? []).sorted()
    }

    private func targetAlbumCount(named name: String) throws -> Int {
        let accounts = try XCTUnwrap(fake.ledger()["accounts"] as? [String: Any])
        let space = try XCTUnwrap(accounts["dst@example.com"] as? [String: Any])
        return (space["albums"] as? [String: [String: Any]] ?? [:]).values.filter { $0["name"] as? String == name }.count
    }

    /// The owner did not confirm: the album of the same title on the target
    /// gets nothing and is not paired, and the next preview asks again.
    func testAnAlbumMatchedByTitleIsLeftAloneUntilConfirmedAndAskedAgain() async throws {
        let own = try makeTargetAlbum("Trip", foreign: false)
        let before = try targetAlbumMembers(own)
        controller.preview()
        await controller.waitUntilIdle()
        var plan = try XCTUnwrap(controller.plans[target.id])
        XCTAssertEqual(plan.albumsTitleMatched.map(\.title), ["Trip"])
        XCTAssertEqual(plan.titleMatchedIDs, ["aid-\(own)"], "the plan names the album by the id the bridge reads it under")
        XCTAssertEqual(plan.summary.titleFills, 1)
        XCTAssertTrue(plan.albumsToCreate.isEmpty)

        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")
        XCTAssertEqual(bridge.allowTitleFills, [false])
        XCTAssertEqual(try targetAlbumMembers(own), before, "nothing was added to the album other people may see")
        XCTAssertEqual(try targetAlbumCount(named: "Trip"), 1, "and no second album was made")
        XCTAssertEqual(controller.results[target.id]?.totals.titleFillsUnconfirmed, 1)
        let holds = events("replicate-apply") { event -> ReplicateAlbumHold? in if case let .replicateAlbum(_, _, _, _, _, _, _, held) = event { held } else { nil } }
        XCTAssertEqual(holds, [.titleUnconfirmed])
        // The photos themselves were copied: only the album is gated.
        XCTAssertEqual(Set(try held("dst@example.com").keys), ["a.jpg", "b.jpg", "c.jpg"])

        controller.preview()
        await controller.waitUntilIdle()
        plan = try XCTUnwrap(controller.plans[target.id])
        XCTAssertEqual(plan.titleMatchedIDs, ["aid-\(own)"], "offered again")
        XCTAssertFalse(controller.titleFillsConfirmed(for: target.id))
    }

    /// Confirmed: the album is filled and paired, so the next preview calls
    /// it paired and asks nothing.
    func testAConfirmedTitleMatchFillsTheAlbumAndTheNextPreviewSaysPaired() async throws {
        let own = try makeTargetAlbum("Trip", foreign: false)
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmTitleFills(for: target.id)
        XCTAssertTrue(controller.titleFillsConfirmed(for: target.id))
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")
        XCTAssertEqual(bridge.allowTitleFills, [true])
        XCTAssertEqual(controller.results[target.id]?.totals.titleFillsUnconfirmed, 0)
        XCTAssertEqual(try targetAlbumMembers(own).count, 3)
        XCTAssertEqual(try targetAlbumCount(named: "Trip"), 1)
        XCTAssertEqual(try albums("dst@example.com"), ["Trip": ["a.jpg", "b.jpg", "c.jpg"]])

        // A later addition to the reference's album: the pairing from the confirmed run carries it, unasked.
        try await upload(Self.referenceAuth, ["d.jpg"])
        try editLedger { accounts in
            var space = accounts["ref@example.com"] as? [String: Any] ?? [:]
            let items = space["items"] as? [String: [String: Any]] ?? [:]
            let media = space["media"] as? [String: String] ?? [:]
            guard let sha1 = items.first(where: { $0.value["name"] as? String == "d.jpg" })?.key, let key = media[sha1] else { return }
            var albums = space["albums"] as? [String: [String: Any]] ?? [:]
            for id in Array(albums.keys) {
                var album = albums[id] ?? [:]
                guard album["name"] as? String == "Trip" else { continue }
                album["media_keys"] = (album["media_keys"] as? [String] ?? []) + [key]
                albums[id] = album
            }
            space["albums"] = albums
            accounts["ref@example.com"] = space
        }
        controller.preview()
        await controller.waitUntilIdle()
        let plan = try XCTUnwrap(controller.plans[target.id])
        XCTAssertEqual(plan.albumsPaired.map(\.title), ["Trip"])
        XCTAssertTrue(plan.albumsTitleMatched.isEmpty)
        XCTAssertTrue(plan.titleMatchedIDs.isEmpty)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(bridge.allowTitleFills, [true, false], "a paired album needs no allowance")
        XCTAssertEqual(try targetAlbumMembers(own).count, 4)
    }

    /// A target album that holds somebody else's photo is shared: it is never
    /// filled, whatever the owner confirmed, and a private album is made.
    func testATargetAlbumWithAForeignMemberIsLeftAloneAndAPrivateAlbumIsCreated() async throws {
        let own = try makeTargetAlbum("Trip", foreign: true)
        let before = try targetAlbumMembers(own)
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.reads[target.id]?.sharedAlbums, 1)
        let plan = try XCTUnwrap(controller.plans[target.id])
        XCTAssertTrue(plan.titleMatchedIDs.isEmpty, "nothing to confirm: the album is not a candidate")
        XCTAssertEqual(plan.albumsToCreate.map(\.title), ["Trip"])
        XCTAssertEqual(plan.albumsToCreate.map(\.adds), [3])

        controller.confirmTitleFills(for: target.id)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")
        XCTAssertEqual(try targetAlbumMembers(own), before, "the shared album is untouched")
        XCTAssertEqual(try targetAlbumCount(named: "Trip"), 2, "a new private album of the same title")
        XCTAssertEqual(controller.results[target.id]?.totals.albumsCreated, 1)
        XCTAssertEqual(controller.results[target.id]?.left, ReplicatePlanSummary())
    }
}

/// The production bridge, with a record of every request and its events.
@MainActor
final class RecordingBridge: ReplicateBridge {
    private let inner: ProcessReplicateBridge
    private(set) var log: [(String, [BridgeEvent])] = []
    private(set) var confirmFlags: [Bool] = []
    private(set) var threadCounts: [Int] = []
    private(set) var allowTitleFills: [Bool] = []

    init(_ inner: ProcessReplicateBridge) { self.inner = inner }

    func run(_ request: BridgeRequest, onEvent: (BridgeEvent) -> Void) async throws -> Int32 {
        var seen: [BridgeEvent] = []
        if request.command == "replicate-apply" {
            confirmFlags.append(request.confirmRemovals ?? false)
            threadCounts.append(request.threads ?? 0)
            allowTitleFills.append(request.allowTitleFills ?? false)
        }
        let code = try await inner.run(request) { event in
            seen.append(event)
            onEvent(event)
        }
        log.append((request.command, seen))
        return code
    }

    func terminate() { inner.terminate() }
}
