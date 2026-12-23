import Foundation
@testable import PhotosBackup
import PhotosBackupCore
import XCTest

/// The Replicate controller against a stand-in bridge: no process, no
/// keychain, no network, no support folder of the app's own.
@MainActor
final class ReplicateControllerTests: XCTestCase {
    // Distinctive local parts, so a leak into the timeline is easy to see.
    private let reference = account("alpha.reference@example.com")
    private let first = account("bravo.target@example.com")
    private let second = account("charlie.target@example.com")
    private var support: URL!
    private var host: StubHost!
    private var bridge: StubBridge!
    private var controller: ReplicateController!
    private var store: ReplicateStore!

    private static func account(_ email: String, checked: Bool = true) -> BackupAccount {
        BackupAccount(id: GoogleSignIn.normalizedEmail(email), email: email, stateFile: "x.json", addedAt: Date(timeIntervalSince1970: 0),
                      storageChecked: checked)
    }

    override func setUp() async throws {
        support = FileManager.default.temporaryDirectory.appendingPathComponent("replicate-controller-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        store = ReplicateStore(supportDirectory: support)
        host = StubHost(accounts: [reference, first, second], credentials: [
            reference.id: "AUTH-REFERENCE", first.id: "AUTH-FIRST", second.id: "AUTH-SECOND",
        ])
        bridge = StubBridge(store: store, accountNames: [
            store.snapshotURL(account: reference.id).path: "reference", store.snapshotURL(account: first.id).path: "first",
            store.snapshotURL(account: second.id).path: "second",
        ])
        controller = ReplicateController(host: host, store: store, bridge: bridge, now: { Date(timeIntervalSince1970: 5_000) })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: support)
    }

    private func commands() -> [String] { bridge.requests.map(\.command) }

    private func json(_ request: BridgeRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: request.encoded()) as? [String: Any])
    }

    private func waitForApply() async {
        for _ in 0..<400 where !bridge.requests.contains(where: { $0.command == "replicate-apply" }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Preview, apply, verify

    func testPreviewThenApplyThenVerifyIsExactlyThisSequenceOfRequests() async throws {
        controller.preview()
        XCTAssertTrue(controller.isRunning)
        await controller.waitUntilIdle()

        XCTAssertEqual(commands(), ["snapshot", "snapshot", "snapshot", "replicate-plan", "replicate-plan"])
        XCTAssertEqual(controller.state.phase, .planned)
        XCTAssertEqual(controller.plans[first.id]?.removalCount, 2)
        XCTAssertEqual(controller.plans[second.id]?.removalCount, 0)
        XCTAssertEqual(controller.plans[first.id]?.removals.trash.map(\.name), ["IMG_2.HEIC", "IMG_9.HEIC"])
        XCTAssertEqual(controller.reads[reference.id]?.items, 10)
        XCTAssertTrue(store.hasRunFiles, "Replicate needs the snapshots and plans from the preview")

        // Snapshots: the reference once, then each target, each with its own credential.
        let snapshots = try bridge.requests.prefix(3).map(json)
        XCTAssertEqual(snapshots.map { $0["auth_data"] as? String }, ["AUTH-REFERENCE", "AUTH-FIRST", "AUTH-SECOND"])
        XCTAssertEqual(snapshots.map { $0["out"] as? String }, [reference, first, second].map { store.snapshotURL(account: $0.id).path })
        for snapshot in snapshots { XCTAssertNil(snapshot["source_auth_data"]) }
        // Plans: no credential at all, source is always the reference's snapshot.
        let plans = try bridge.requests.suffix(2).map(json)
        for plan in plans {
            XCTAssertNil(plan["auth_data"])
            XCTAssertNil(plan["source_auth_data"])
            XCTAssertEqual(plan["source"] as? String, store.snapshotURL(account: reference.id).path)
        }
        XCTAssertEqual(plans.map { $0["target"] as? String }, [first, second].map { store.snapshotURL(account: $0.id).path })
        XCTAssertEqual(plans.map { $0["ledger"] as? String },
                       [first, second].map { store.ledgerURL(reference: reference.id, target: $0.id).path })

        controller.confirmRemovals(for: first.id)
        XCTAssertTrue(controller.removalsConfirmed(for: first.id))
        host.threads = 6
        controller.replicate()
        XCTAssertEqual(controller.state.phase, .applying)
        await controller.waitUntilIdle()

        XCTAssertEqual(commands(), ["snapshot", "snapshot", "snapshot", "replicate-plan", "replicate-plan",
                                    "replicate-apply", "replicate-apply",
                                    "snapshot", "replicate-plan", "snapshot", "replicate-plan"])
        let applies = try bridge.requests.filter { $0.command == "replicate-apply" }.map(json)
        // Each apply writes to its own target and reads from the reference.
        XCTAssertEqual(applies.map { $0["auth_data"] as? String }, ["AUTH-FIRST", "AUTH-SECOND"])
        XCTAssertEqual(applies.map { $0["source_auth_data"] as? String }, ["AUTH-REFERENCE", "AUTH-REFERENCE"])
        // Removals are confirmed for the target whose sheet the owner confirmed, and only for it.
        XCTAssertEqual(applies.map { $0["confirm_removals"] as? Bool }, [true, false])
        XCTAssertEqual(applies.map { $0["threads"] as? Int }, [6, 6])
        XCTAssertEqual(applies.map { $0["plan"] as? String }, [first, second].map { store.planURL(target: $0.id).path })
        XCTAssertEqual(applies.map { $0["target"] as? String }, [first, second].map { store.snapshotURL(account: $0.id).path })
        // Plan, target snapshot, ledger and credential of one apply all belong to the same target, and the
        // reference's snapshot is the one the plan was made from; the app does not leave that to the bridge's refusal.
        XCTAssertEqual(applies.map { $0["ledger"] as? String }, [first, second].map { store.ledgerURL(reference: reference.id, target: $0.id).path })
        XCTAssertEqual(applies.map { $0["source"] as? String }, [reference, reference].map { store.snapshotURL(account: $0.id).path })
        XCTAssertEqual(Set(applies.compactMap { $0["plan"] as? String }).count, 2, "one plan file per target")
        XCTAssertEqual(applies.map { $0["work_dir"] as? String }, [store.workDirectory.path, store.workDirectory.path])
        // The verification reads the target again, then plans against the reference's snapshot.
        let verifySnapshots = try bridge.requests.suffix(4).filter { $0.command == "snapshot" }.map(json)
        XCTAssertEqual(verifySnapshots.map { $0["auth_data"] as? String }, ["AUTH-FIRST", "AUTH-SECOND"])

        XCTAssertEqual(controller.state.phase, .finished)
        XCTAssertEqual(controller.results[first.id]?.totals.copied, 2)
        XCTAssertEqual(controller.results[first.id]?.totals.trashed, 2)
        XCTAssertEqual(controller.results[first.id]?.removalsConfirmed, true)
        XCTAssertEqual(controller.results[second.id]?.removalsConfirmed, false)
        XCTAssertEqual(controller.results[first.id]?.left, ReplicatePlanSummary())
        // The fresh read of the first target charges 4096 bytes for one of its two copied items.
        XCTAssertEqual(controller.results[first.id]?.charge?.found, 2)
        XCTAssertEqual(controller.results[first.id]?.charge?.items, 1)
        XCTAssertEqual(controller.results[first.id]?.charge?.bytes, 4096)
        XCTAssertEqual(controller.results[second.id]?.charge?.bytes, 0)
        XCTAssertFalse(store.hasRunFiles, "snapshots and plans are removed when the run ends")
    }

    /// The number on the sheet's button is the number the confirmation stores and
    /// the run is allowed to trash, and the account named is the one that is sent.
    func testTheRemovalButtonStatesTheNumberThatIsConfirmedAndTheAccountThatIsSent() async throws {
        bridge.firstTrash = [("d1", "a.heic"), ("d2", "b.heic"), ("d3", "c.heic")]
        controller.preview()
        await controller.waitUntilIdle()
        let plan = try XCTUnwrap(controller.plans[first.id])
        let button = RemovalWarningSheet.confirmTitle(count: plan.removalCount, account: first.title)
        XCTAssertEqual(button, "Move 3 items to the trash on \(first.email ?? "")")
        controller.confirmRemovals(for: first.id)
        XCTAssertEqual(controller.state.confirmed[first.id], plan.removalCount, "what is stored is what the button said")
        controller.replicate()
        await controller.waitUntilIdle()
        let apply = try XCTUnwrap(bridge.requests.first { $0.command == "replicate-apply" })
        XCTAssertEqual(apply.confirmRemovals, true)
        XCTAssertEqual(apply.authData, "AUTH-FIRST", "the account named on the button is the one written to")
    }

    func testTheAlbumButtonStatesTheNumberThatIsConfirmedAndTheAccountThatIsSent() async throws {
        bridge.titleAlbums = [("t5", "Holidays"), ("t6", "Pets"), ("t7", "School")]
        controller.preview()
        await controller.waitUntilIdle()
        let plan = try XCTUnwrap(controller.plans[first.id])
        XCTAssertEqual(TitleFillSheet.confirmTitle(count: plan.titleMatchedIDs.count, account: first.title),
                       "Add to these 3 albums on \(first.email ?? "")")
        controller.confirmTitleFills(for: first.id)
        XCTAssertEqual(controller.state.confirmedTitleFills[first.id]?.count, plan.albumsTitleMatched.count)
        controller.replicate()
        await controller.waitUntilIdle()
        let apply = try XCTUnwrap(bridge.requests.first { $0.command == "replicate-apply" })
        XCTAssertEqual(apply.allowTitleFills, true)
        XCTAssertEqual(apply.authData, "AUTH-FIRST")
    }

    func testAnUnconfirmedTargetNeverGetsConfirmedRemovals() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        let applies = try bridge.requests.filter { $0.command == "replicate-apply" }.map(json)
        XCTAssertEqual(applies.map { $0["confirm_removals"] as? Bool }, [false, false])
    }

    func testAConfirmationIsLostWhenThePreviewIsRunAgain() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmRemovals(for: first.id)
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertFalse(controller.removalsConfirmed(for: first.id))
        controller.replicate()
        await controller.waitUntilIdle()
        let applies = try bridge.requests.filter { $0.command == "replicate-apply" }.map(json)
        XCTAssertEqual(applies.map { $0["confirm_removals"] as? Bool }, [false, false])
    }

    func testRemovalsThatCannotBeListedByNameAreNeverConfirmed() async throws {
        bridge.writesPlanFile = false
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[first.id]?.removalsUnlisted, true)
        controller.confirmRemovals(for: first.id)
        XCTAssertFalse(controller.removalsConfirmed(for: first.id))
        controller.replicate()
        await controller.waitUntilIdle()
        let applies = try bridge.requests.filter { $0.command == "replicate-apply" }.map(json)
        XCTAssertEqual(applies.first?["confirm_removals"] as? Bool, false)
    }

    func testAnAccountWithNothingToDoIsNotApplied() async throws {
        bridge.secondHasWork = false
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try bridge.requests.filter { $0.command == "replicate-apply" }.map(json).map { $0["auth_data"] as? String }, ["AUTH-FIRST"])
        XCTAssertNil(controller.results[second.id])
    }

    // MARK: - Targets

    func testASwitchedOffTargetIsNeverReadPlannedOrApplied() async throws {
        controller.setTarget(second.id, on: false)
        XCTAssertFalse(controller.isTargetOn(second.id))
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(commands(), ["snapshot", "snapshot", "replicate-plan"])
        XCTAssertNil(controller.plans[second.id])
        XCTAssertFalse(try bridge.requests.map(json).contains { $0["auth_data"] as? String == "AUTH-SECOND" })
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try bridge.requests.filter { $0.command == "replicate-apply" }.map(json).map { $0["auth_data"] as? String }, ["AUTH-FIRST"])
    }

    func testSwitchingATargetOffAfterThePreviewKeepsItOutOfTheRun() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        controller.setTarget(first.id, on: false)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try bridge.requests.filter { $0.command == "replicate-apply" }.map(json).map { $0["auth_data"] as? String }, ["AUTH-SECOND"])
    }

    func testWithEveryTargetOffNothingStartsAndTheReasonIsGiven() async {
        controller.setTarget(first.id, on: false)
        controller.setTarget(second.id, on: false)
        XCTAssertFalse(controller.canPreview)
        controller.preview()
        XCTAssertTrue(bridge.requests.isEmpty)
        XCTAssertEqual(controller.notice, ReplicateEligibility.Blocked.allSwitchedOff.text)
        controller.setTarget(first.id, on: true)
        XCTAssertTrue(controller.canPreview)
    }

    func testAPlanOnlyForASwitchedOffTargetCannotBeReplicated() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        controller.setTarget(first.id, on: false)
        controller.setTarget(second.id, on: false)
        XCTAssertFalse(controller.canReplicate)
    }

    func testAnAccountLeftOutOfBackupsIsNeverReadOrFilled() async throws {
        host.backupChoice = .chosen
        var ticked = first
        ticked.chosen = true
        var left = second
        left.chosen = false
        host.accounts = [reference, ticked, left]
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(commands(), ["snapshot", "snapshot", "replicate-plan"])
        XCTAssertEqual(controller.eligibility.excluded.map(\.reason), [.leftOutOfBackups])
        XCTAssertFalse(try bridge.requests.map(json).contains { $0["auth_data"] as? String == "AUTH-SECOND" })
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try bridge.requests.filter { $0.command == "replicate-apply" }.map(json).map { $0["auth_data"] as? String }, ["AUTH-FIRST"])
    }

    func testForgettingAnAccountKeepsItsPairingWithoutTitlesAndDeletesThePlansFiles() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        let ledger = store.ledgerURL(reference: reference.id, target: first.id)
        try Data(#"{"v":1,"library":["d1"],"albums":{"s1":{"target":"t1","title":"Summer in Jibhi","members":["d1"]}}}"#.utf8).write(to: ledger)
        XCTAssertTrue(store.hasRunFiles)
        controller.forget(account: reference.id)
        let kept = try String(contentsOf: ledger, encoding: .utf8)
        XCTAssertTrue(kept.contains("t1"))
        XCTAssertFalse(kept.contains("Jibhi") || kept.contains("title"))
        XCTAssertFalse(store.hasRunFiles, "the snapshots and plans hold titles")
        XCTAssertEqual(controller.state.phase, .idle)
        XCTAssertTrue(controller.plans.isEmpty)
    }

    func testLeftoverRunFilesAreDiscardedWhenNothingIsRunning() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertTrue(store.hasRunFiles)
        // A plan on screen is kept; after a quit-and-relaunch there is none, and the files go.
        controller.discardLeftovers()
        XCTAssertTrue(store.hasRunFiles, "the plan on screen needs them")
        let relaunched = ReplicateController(host: host, store: store, bridge: bridge)
        relaunched.discardLeftovers()
        XCTAssertFalse(store.hasRunFiles)
    }

    func testTheSwitchesCannotBeChangedWhileARunIsGoing() async throws {
        bridge.holdApply = true
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await waitForApply()
        controller.setTarget(first.id, on: false)
        XCTAssertTrue(controller.isTargetOn(first.id))
        controller.stop()
        await controller.waitUntilIdle()
    }

    func testOnlyAccountsPastTheirStorageCheckAreRead() async throws {
        host.accounts = [reference, first, Self.account("delta.waiting@example.com", checked: false)]
        host.credentials["delta.waiting@example.com"] = "AUTH-DELTA"
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(commands(), ["snapshot", "snapshot", "replicate-plan"])
        XCTAssertFalse(try bridge.requests.map(json).contains { $0["auth_data"] as? String == "AUTH-DELTA" })
        XCTAssertEqual(controller.eligibility.excluded.map(\.reason), [.storageNotChecked])
    }

    func testFewerThanTwoAccountsStartNothing() async {
        host.accounts = [reference]
        XCTAssertFalse(controller.canPreview)
        controller.preview()
        XCTAssertTrue(bridge.requests.isEmpty)
        XCTAssertEqual(controller.state.phase, .idle)
        XCTAssertNotNil(controller.notice)
    }

    func testTheReferenceChoiceIsRememberedAndFollowedByTheRequests() async throws {
        controller.chooseReference(second.id)
        XCTAssertEqual(host.referenceChoice, second.id)
        controller.preview()
        await controller.waitUntilIdle()
        let snapshots = try bridge.requests.prefix(3).map(json)
        XCTAssertEqual(snapshots.first?["auth_data"] as? String, "AUTH-SECOND")
        XCTAssertEqual(Set(snapshots.dropFirst().compactMap { $0["auth_data"] as? String }), ["AUTH-REFERENCE", "AUTH-FIRST"])
    }

    func testChoosingAnotherReferenceDropsThePlan() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .planned)
        controller.chooseReference(first.id)
        XCTAssertEqual(controller.state.phase, .idle)
        XCTAssertTrue(controller.plans.isEmpty)
        XCTAssertFalse(store.hasRunFiles)
    }

    // MARK: - Busy

    func testAPreviewWillNotStartWhileABackupRuns() async {
        host.backupRunning = true
        XCTAssertFalse(controller.canPreview)
        controller.preview()
        XCTAssertTrue(bridge.requests.isEmpty)
        XCTAssertFalse(controller.isRunning)
        XCTAssertNotNil(controller.notice)
    }

    func testReplicateWillNotStartIfABackupBeganAfterThePreview() async {
        controller.preview()
        await controller.waitUntilIdle()
        let before = bridge.requests.count
        host.backupRunning = true
        XCTAssertFalse(controller.canReplicate)
        controller.replicate()
        XCTAssertEqual(bridge.requests.count, before)
        XCTAssertEqual(controller.state.phase, .planned)
    }

    func testAnICloudImportOrAMessagesScanBlocksReplicateWithItsOwnWords() async {
        for (what, text) in [("An iCloud import", "An iCloud import is running. Replicate can start when it ends."),
                             ("A Messages scan", "A Messages scan is running. Replicate can start when it ends.")] {
            host.busyWith = what
            XCTAssertFalse(controller.canPreview, what)
            XCTAssertEqual(controller.busyNotice, text)
            controller.preview()
            XCTAssertTrue(bridge.requests.isEmpty, what)
            XCTAssertEqual(controller.notice, text)
            XCTAssertEqual(controller.state.phase, .idle)
        }
        host.busyWith = nil
        XCTAssertNil(controller.busyNotice)
        XCTAssertTrue(controller.canPreview)
    }

    func testAnImportThatBeginsAfterThePreviewStopsReplicate() async {
        controller.preview()
        await controller.waitUntilIdle()
        host.busyWith = "An iCloud import"
        XCTAssertFalse(controller.canReplicate)
        controller.replicate()
        XCTAssertEqual(bridge.requests.filter { $0.command == "replicate-apply" }.count, 0)
        XCTAssertEqual(controller.state.phase, .planned)
    }

    /// Only a run that failed is a problem: a "Backup stopped" notification, and the
    /// hour's one notification, must not be spent on a held list or a 429 wait.
    func testOnlyAFailedRunIsLoggedAsAProblemAndUnderItsOwnCategory() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        bridge.planHeld = ReplicatePlanHeld(removals: .sourceIncomplete, albumCreate: .targetIncomplete)
        bridge.snapshotUndecoded = 1
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        bridge.applyFailures = [("a.jpg", "refused")]
        bridge.albumFailures = [("Trip", "400")]
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished)
        XCTAssertTrue(host.logged.contains { $0.message.contains("slow down") }, "the 429 wait was logged")
        XCTAssertTrue(host.logged.allSatisfy { $0.category == .replicate })
        XCTAssertEqual(host.logged.filter(\.problem).count, 0, host.logged.filter(\.problem).map(\.message).joined(separator: "\n"))

    }

    /// The page's proof that the copies cost nothing: not from a read that does not show them.
    func testCopiesTheReadBackDoesNotShowAreNeverCalledFree() async throws {
        bridge.emptyReadBack = true
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        let result = try XCTUnwrap(controller.results[first.id])
        XCTAssertEqual(result.charge?.copies, 2)
        XCTAssertEqual(result.charge?.found, 0)
        XCTAssertEqual(ReplicateView.storageLines(result.charge, everyCopyReported: true).map(\.text),
                       ["2 of 2 copies were not found again, so their charge is not known."])
    }

    func testACopyCountedButNeverNamedHasNoKnownCharge() async throws {
        bridge.doneCopiedExtra = 3
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        let charge = try XCTUnwrap(controller.results[second.id]?.charge)
        XCTAssertEqual(charge.copies, 2 + 2, "two named, and two of the four the total counts that no event named")
        XCTAssertFalse(charge.confirmsNothingCharged(everyCopyReported: true))
    }

    /// Holds and fills only: none of the two counts the check used to compare
    /// is above zero, so a list lost whole said nothing at all.
    func testAnAlbumListThatCannotBeReadIsUnlistedWhateverItHeld() async throws {
        var summary = ReplicatePlanSummary()
        summary.albumsHeldShared = 2
        summary.albumsHeldUntitled = 1
        var fill = ReplicatePlanSummary()
        fill.albumsFill = 1
        for (counts, file) in [(summary, #"{"albums":null}"#), (summary, #"{"albums":[5]}"#), (summary, "not json"),
                               (summary, #"{"albums":[]}"#), (fill, #"{"albums":[]}"#), (ReplicatePlanSummary(), #"{"albums":null}"#)] {
            bridge.summaryOverride = counts
            bridge.planFileOverride = file
            controller.preview()
            await controller.waitUntilIdle()
            let plan = try XCTUnwrap(controller.plans[first.id])
            XCTAssertTrue(plan.albumsUnlisted, "\(counts) \(file)")
            XCTAssertEqual(ReplicateView.unlistedAlbumLines(plan).first, ReplicateView.albumListUnreadable)
        }
    }

    /// The held counts are still said, from the plan's numbers.
    func testHeldAlbumsAreStillCountedWhenTheyCannotBeListed() async throws {
        var summary = ReplicatePlanSummary()
        summary.albumsHeldShared = 2
        summary.albumsHeldUntitled = 1
        bridge.summaryOverride = summary
        bridge.planFileOverride = "not json"
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(ReplicateView.unlistedAlbumLines(try XCTUnwrap(controller.plans[first.id])),
                       [ReplicateView.albumListUnreadable, ReplicateView.heldSharedLine(2), ReplicateView.heldUntitledCount(1)])
    }

    /// The bridge does not count a shared album that would have received
    /// nothing, and the app still lists it: not an unreadable list.
    func testASharedAlbumWithNothingToAddDoesNotMakeTheListUnreadable() async throws {
        bridge.heldAlbums = [("t9", "Family trip", 0)]
        var summary = ReplicatePlanSummary()
        summary.albumsCreate = 1
        summary.albumsFill = 1
        bridge.summaryOverride = summary
        controller.preview()
        await controller.waitUntilIdle()
        let plan = try XCTUnwrap(controller.plans[first.id])
        XCTAssertEqual(plan.albumsHeldShared.map(\.title), ["Family trip"])
        XCTAssertFalse(plan.albumsUnlisted)
    }

    /// Stop during the apply: the bridge never sends `replicate_done`, so nothing
    /// is known of the trash, the archive or the favourites, and nothing was checked.
    func testAStoppedRunIsNotCalledDoneAndShowsNoBareZeros() async throws {
        bridge.holdApply = true
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmRemovals(for: first.id)
        controller.replicate()
        for _ in 0..<400 where !bridge.requests.contains(where: { $0.command == "replicate-apply" }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        controller.stop()
        await controller.waitUntilIdle()
        let result = try XCTUnwrap(controller.results[first.id])
        let phase = controller.state.phase
        XCTAssertEqual(ReplicateView.resultHeading(result, phase: phase), "Stopped")
        let rows = ReplicateView.resultRows(result)
        XCTAssertEqual(rows.map(\.label), ["Photos copied", "Failed", "Albums created, filled", "Archive, favourites changed", "Moved to the trash"])
        XCTAssertEqual(Set(rows.map(\.value)), ["not known"])
        XCTAssertTrue(ReplicateView.lowerBoundNote(result, phase: phase).hasSuffix("Preview again to see what is left."))
        XCTAssertEqual(ReplicateView.storageLines(result, phase: phase).map(\.text), [ReplicateView.chargeNotChecked])
    }

    func testAFailedRunSaysWhatItKnowsAsAtLeast() async throws {
        bridge.applyFatal = (.network, "offline")
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        let result = try XCTUnwrap(controller.results[first.id])
        XCTAssertEqual(ReplicateView.resultHeading(result, phase: controller.state.phase), "Failed")
        XCTAssertEqual(ReplicateView.resultRows(result).first, ReplicateView.ResultRow(label: "Photos copied", value: "at least 1"))
        XCTAssertFalse(ReplicateView.resultRows(result).contains { $0.value.hasPrefix("0") })
    }

    func testABackupAfterThePreviewDiscardsThePlan() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmRemovals(for: first.id)
        controller.accountWriteStarting()
        XCTAssertEqual(controller.state.phase, .idle)
        XCTAssertTrue(controller.plans.isEmpty)
        XCTAssertFalse(store.hasRunFiles)
        XCTAssertEqual(controller.notice, "A backup ran since the preview. Preview again.")
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertFalse(bridge.requests.contains { $0.command == "replicate-apply" })
    }

    /// A finished run has no plan left to run, so what it says stays on screen.
    func testABackupLeavesAFinishedRunOnScreen() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        controller.accountWriteStarting()
        XCTAssertEqual(controller.state.phase, .finished)
        XCTAssertNotNil(controller.results[first.id])
        XCTAssertNil(controller.notice)
    }

    /// The first try ends in a 429 after the confirmed removals were sent, and
    /// the new plan finds nothing left: no `replicate_done` ever arrives.
    private func targetLineAfterARateLimit(confirmRemovals: Bool) async throws -> String {
        controller = controller(clock: FakeClock())
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        let snapshot = store.snapshotURL(account: first.id).path
        bridge.afterFatal = { [bridge] in bridge?.applied.insert(snapshot) }
        controller.preview()
        await controller.waitUntilIdle()
        if confirmRemovals { controller.confirmRemovals(for: first.id) }
        controller.replicate()
        await controller.waitUntilIdle()
        return try XCTUnwrap(host.logged.map(\.message).first { $0.contains(": copied") })
    }

    /// The timeline is the lasting record: it must not deny a removal it was never told about.
    func testTheTimelineNeverWritesAZeroItWasNotTold() async throws {
        let line = try await targetLineAfterARateLimit(confirmRemovals: true)
        XCTAssertTrue(line.hasSuffix(": copied: at least 1; failed: not known; albums created: not known; moved to the trash: not known"), line)
    }

    func testTheTimelineSaysNoRemovalWhenNoneWasSent() async throws {
        let line = try await targetLineAfterARateLimit(confirmRemovals: false)
        XCTAssertTrue(line.hasSuffix("; moved to the trash: 0"), line)
    }

    func testEachHeldCountAloneMakesTheListUnlisted() async throws {
        var shared = ReplicatePlanSummary()
        shared.albumsHeldShared = 1
        var untitled = ReplicatePlanSummary()
        untitled.albumsHeldUntitled = 1
        for counts in [shared, untitled] {
            bridge.summaryOverride = counts
            bridge.planFileOverride = #"{"albums":[]}"#
            controller.preview()
            await controller.waitUntilIdle()
            XCTAssertEqual(controller.plans[first.id]?.albumsUnlisted, true, "\(counts)")
        }
    }

    func testRemovingAnAccountWithAPlanOnScreenSaysWhyItWentAway() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmRemovals(for: first.id)
        controller.forget(account: "unrelated@example.com")
        XCTAssertEqual(controller.state.phase, .idle)
        XCTAssertEqual(controller.notice, "An account was removed since the preview. Preview again.")
    }

    /// Files a quit or a crash left behind, with no plan on screen.
    func testRemovingAnAccountDeletesLeftoverRunFiles() throws {
        try store.prepare()
        try Data("{}".utf8).write(to: store.snapshotURL(account: first.id))
        controller.forget(account: first.id)
        XCTAssertFalse(store.hasRunFiles)
        XCTAssertNil(controller.notice)
    }

    /// A command added to the bridge later is taken for a write until it is listed as read-only.
    func testOnlyTheListedGpmcCommandsLeaveThePlan() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        for command in ["serve", "version", "check-auth", "verify-original", "snapshot", "replicate-plan", "replicate-apply"] {
            AccountWrites.sending(gpmc: command)
            XCTAssertEqual(controller.state.phase, .planned, command)
        }
        AccountWrites.sending(gpmc: "something-new")
        XCTAssertEqual(controller.state.phase, .idle)
    }

    /// The iCloud helper uploads out of the app's sight, so handing it a backup is the last point to act.
    func testHandingTheICloudHelperABackupDiscardsThePlanAndNothingElseDoes() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        let pipe = Pipe()
        func hand(_ command: ICloudCommand) throws {
            try ICloudSource.send(ICloudRequest(command: command, account: "nobody@example.com", stateDir: "/nowhere"), to: pipe.fileHandleForWriting)
        }
        for command in [ICloudCommand.status, .signIn, .sendCode, .verify2FA, .reclaimStatus, .reclaimPreview, .reclaim] { try hand(command) }
        XCTAssertEqual(controller.state.phase, .planned)
        try hand(.backup)
        XCTAssertEqual(controller.state.phase, .idle)
        XCTAssertEqual(controller.notice, "A backup ran since the preview. Preview again.")
    }

    func testAFailedRunIsOneProblemUnderTheReplicateCategory() async throws {
        bridge.applyFatal = (.storageFull, "quota")
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        let problems = host.logged.filter(\.problem)
        guard problems.count == 1 else { return XCTFail("\(problems.map(\.message))") }
        XCTAssertTrue(problems[0].message.hasPrefix("Replicate failed"))
        XCTAssertEqual(problems[0].category, .replicate)
    }

    func testTheControllerCountsAsRunningFromTheApplyUntilItEnds() async {
        bridge.holdApply = true
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertFalse(controller.isRunning)
        controller.replicate()
        XCTAssertTrue(controller.isRunning)
        await waitForApply()
        XCTAssertTrue(controller.isRunning)
        controller.stop()
        await controller.waitUntilIdle()
        XCTAssertFalse(controller.isRunning)
    }

    // MARK: - Stop and failure

    func testStopEndsTheBridgeAndARunCanStartAgain() async throws {
        bridge.holdApply = true
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await waitForApply()
        controller.stop()
        XCTAssertTrue(bridge.terminated)
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .failed(.stopped))
        XCTAssertFalse(store.hasRunFiles)
        XCTAssertTrue(controller.canPreview)

        bridge.holdApply = false
        bridge.terminated = false
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .planned)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished)
    }

    /// A Stop pressed between a retry's re-plan and its next apply finds no child
    /// to end (the plan file is being read), so the loop itself has to hear it.
    func testAStopDuringTheReplanAfterARateLimitLaunchesNoFurtherRequest() async throws {
        controller = controller(clock: FakeClock())
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        bridge.afterFatal = { [bridge] in bridge?.firstTrash.append(("d9", "IMG_NEW.HEIC")) }
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmRemovals(for: first.id)
        // The new plan lists a removal the owner did not see: that line is written right after the re-plan.
        host.onLog = { [unowned self] message in if message.contains("did not confirm") { controller.stop() } }
        controller.replicate()
        await controller.waitUntilIdle()

        XCTAssertEqual(bridge.requests.filter { $0.command == "replicate-apply" }.count, 1, "no apply after the Stop")
        XCTAssertEqual(controller.state.phase, .failed(.stopped))
        XCTAssertNil(controller.applying)
    }

    func testAHoldDuringThePreviewIsShownWithItsCountdown() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        bridge.previewSnapshotRateLimits = 1
        var seen: ReplicateHold?
        clock.onSleep = { [unowned self] in if seen == nil { seen = controller.reading?.hold } }
        controller.preview()
        await controller.waitUntilIdle()
        let hold = try XCTUnwrap(seen, "the reading panel carries the hold while it waits")
        XCTAssertEqual(hold.retry, 1)
        XCTAssertNil(controller.reading)
        XCTAssertEqual(controller.state.phase, .planned)
    }

    // MARK: - Settings change during a run

    func testATargetUntickedDuringTheRunIsLeftOutAtItsTurnAndNotChanged() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        var switched = false
        host.onLog = { [unowned self] message in
            if message.contains("copied"), !switched {
                switched = true
                host.backupChoice = .chosen
            }
        }
        // Only the first target stays ticked for backups.
        let keep = host.accounts.map { account -> BackupAccount in
            var copy = account
            copy.chosen = account.id != second.id
            return copy
        }
        host.accounts = keep
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(bridge.requests.filter { $0.command == "replicate-apply" }.count, 1, "the second target was never applied to")
        XCTAssertEqual(controller.results[second.id]?.leftOutDuringRun, true)
        XCTAssertEqual(controller.results[second.id]?.totals.copied, 0)
        XCTAssertEqual(controller.results[first.id]?.leftOutDuringRun, false)
        XCTAssertTrue(host.logged.contains { $0.message.contains("left out during the run") && !$0.problem })
        // The check afterwards reads only the target that stayed.
        XCTAssertEqual(bridge.requests.filter { $0.command == "snapshot" }.count, 3 + 1)
        XCTAssertEqual(controller.state.phase, .finished)
    }

    func testATargetSwitchedOffDuringAHoldIsNotTriedAgainAndKeepsWhatItCopied() async throws {
        controller = controller(clock: FakeClock())
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        controller.preview()
        await controller.waitUntilIdle()
        host.onLog = { [unowned self] message in if message.contains("slow down") { host.targetsOff.insert(first.id) } }
        controller.replicate()
        await controller.waitUntilIdle()
        let applies = bridge.requests.filter { $0.command == "replicate-apply" }
        XCTAssertEqual(applies.count, 2, "the first target's one try, then the second target")
        XCTAssertEqual(controller.results[first.id]?.leftOutDuringRun, true)
        XCTAssertEqual(controller.results[first.id]?.totals.copied, 1, "the copy made before the limit is still counted")
        XCTAssertEqual(controller.results[first.id]?.countsAreLowerBound, true)
        XCTAssertEqual(controller.state.phase, .finished)
    }

    // MARK: - What a Stop or a failure during the hold keeps

    func testAStopDuringAHoldKeepsTheCountsOfTheTriesSoFar() async throws {
        controller = controller(clock: FakeClock())
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        controller.preview()
        await controller.waitUntilIdle()
        host.onLog = { [unowned self] message in if message.contains("slow down") { controller.stop() } }
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .failed(.stopped))
        XCTAssertEqual(controller.results[first.id]?.totals.copied, 1)
        XCTAssertEqual(controller.results[first.id]?.countsAreLowerBound, true)
    }

    func testAFailedReReadAfterAHoldKeepsTheCountsOfTheTriesSoFar() async throws {
        controller = controller(clock: FakeClock())
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        bridge.afterFatal = { [bridge] in bridge?.launchError = "the uploader would not start" }
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        guard case .failed = controller.state.phase else { return XCTFail("\(controller.state.phase)") }
        XCTAssertEqual(controller.results[first.id]?.totals.copied, 1)
    }

    func testAnOutOfRoomRunFailsWithWordsAndCanStartAgain() async throws {
        bridge.applyFatal = (.storageFull, "quota")
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        guard case let .failed(.message(text)) = controller.state.phase else { return XCTFail("\(controller.state.phase)") }
        XCTAssertTrue(text.contains("out of storage"))
        XCTAssertEqual(controller.notice, text)
        // Not the second target: one account at a time, and the run ends at the first failure.
        XCTAssertEqual(bridge.requests.filter { $0.command == "replicate-apply" }.count, 1)
        XCTAssertTrue(controller.canPreview)
    }

    func testABridgeThatCannotStartFailsThePreview() async {
        bridge.launchError = "The uploader is not installed."
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .failed(.message("The uploader is not installed.")))
    }

    // MARK: - Rate limit

    /// A clock the tests move by sleeping: no test waits for a minute.
    @MainActor
    final class FakeClock {
        var date = Date(timeIntervalSince1970: 10_000)
        var slept: [TimeInterval] = []
        var onSleep: (() -> Void)?
        func sleep(_ seconds: TimeInterval) async {
            slept.append(seconds)
            date += seconds
            onSleep?()
        }
    }

    private func controller(clock: FakeClock) -> ReplicateController {
        ReplicateController(host: host, store: store, bridge: bridge, now: { clock.date }, sleep: { await clock.sleep($0) })
    }

    private func appliedThreads() throws -> [Int?] {
        try bridge.requests.filter { $0.command == "replicate-apply" }.map(json).map { $0["threads"] as? Int }
    }

    func testARateLimitHoldsReadsAndPlansAgainAndAppliesWithHalfTheThreads() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        host.threads = 8
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 2
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmRemovals(for: first.id)
        let before = bridge.requests.count
        controller.replicate()
        await controller.waitUntilIdle()

        // First target: apply, read, plan, apply, read, plan, apply; then the second target and the verification.
        let sequence = bridge.requests.dropFirst(before).map(\.command)
        XCTAssertEqual(Array(sequence.prefix(7)), ["replicate-apply", "snapshot", "replicate-plan", "replicate-apply", "snapshot", "replicate-plan", "replicate-apply"])
        XCTAssertEqual(try appliedThreads(), [8, 4, 2, 8], "halved each time, never for the next target")
        // The rate-limit rule: a minute, then two, each shown to the page as a countdown.
        XCTAssertEqual(clock.slept.reduce(0, +), 180, accuracy: 0.001)
        XCTAssertEqual(controller.state.phase, .finished)
        // The re-read signs in as the target again, with no reference credential.
        let reads = try bridge.requests.dropFirst(before).prefix(6).filter { $0.command == "snapshot" }.map(json)
        XCTAssertEqual(reads.map { $0["auth_data"] as? String }, ["AUTH-FIRST", "AUTH-FIRST"])
        // The new plan has the same two removals the owner confirmed, so the confirmation carries over.
        let applies = try bridge.requests.filter { $0.command == "replicate-apply" }.map(json)
        XCTAssertEqual(applies.map { $0["confirm_removals"] as? Bool }, [true, true, true, false])
        XCTAssertEqual(controller.results[first.id]?.removalsConfirmed, true)
        XCTAssertEqual(controller.results[first.id]?.confirmationLapsed, false)
        // Each failed try copied one item before its limit, and the last try reported two: all of it counts.
        XCTAssertEqual(controller.results[first.id]?.totals.copied, 4)
        XCTAssertEqual(controller.results[first.id]?.countsAreLowerBound, true, "the failed tries sent no replicate_done")
        XCTAssertEqual(controller.results[second.id]?.countsAreLowerBound, false)
    }

    func testEveryCountOfAFailedTryIsCarriedAcrossARetry() async throws {
        controller = controller(clock: FakeClock())
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        bridge.eventsBeforeFatal = [.replicateAlbum(source: "s", target: "t", title: "Trip", created: true, added: 3),
                                    .replicateAlbum(source: "s2", target: "t2", title: "Pets", created: false, added: 2, adopted: true),
                                    .replicateFlagFailed(dedup: "f", name: "x.heic", count: 1, message: "refused", retryable: false),
                                    .replicateFlagFailed(dedup: nil, name: "", count: 4, message: "batch refused", retryable: true),
                                    .replicateItemFailed(dedup: "g", name: "y.heic", message: "bad", retryable: false),
                                    .replicateAlbumFailed(source: "s3", title: "Odd", message: "400", retryable: false)]
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        let totals = try XCTUnwrap(controller.results[first.id]?.totals)
        XCTAssertEqual(totals.albumsCreated, 1)
        XCTAssertEqual(totals.albumsFilled, 1)
        XCTAssertEqual(totals.albumsAdopted, 1)
        XCTAssertEqual(totals.albumAdds, 5)
        XCTAssertEqual(totals.flagsFailed, 5, "one single refusal plus a whole refused batch of four, counted by count and not by line")
        XCTAssertEqual(totals.failed, 1)
        XCTAssertEqual(totals.albumsFailed, 1)
        XCTAssertEqual(totals.copied, 3, "one copied before the limit, two in the last try")
        XCTAssertEqual(controller.results[first.id]?.countsAreLowerBound, true)
        // The names of the failed file stay on the page, never the timeline.
        for line in host.logged.map(\.message) { XCTAssertFalse(line.contains("x.heic") || line.contains("y.heic"), line) }
    }

    func testA429DuringTheReReadAfterTheRunIsHeldAndRetriedNotFatal() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        bridge.snapshotRateLimits = 2
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, controller.notice ?? "")
        XCTAssertEqual(clock.slept.reduce(0, +), 60 + 120, accuracy: 0.001, "the same rule: a minute, then two")
        XCTAssertEqual(controller.results[first.id]?.left, ReplicatePlanSummary())
        XCTAssertEqual(commands().filter { $0 == "snapshot" }.count, 3 + 2 + 2, "the limited reads are asked again")
    }

    func testA429ThatNeverEndsInTheReReadFailsAfterThreeHolds() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        bridge.snapshotRateLimits = 99
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        guard case let .failed(.message(text)) = controller.state.phase else { return XCTFail("\(controller.state.phase)") }
        XCTAssertTrue(text.contains("slow down"))
        XCTAssertEqual(clock.slept.reduce(0, +), 60 + 120 + 240, accuracy: 0.001)
    }

    func testAnApplyThatExitsCleanlyWithoutAResultIsAFailure() async throws {
        bridge.omitDone = true
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        guard case let .failed(.message(text)) = controller.state.phase else { return XCTFail("\(controller.state.phase)") }
        XCTAssertTrue(text.contains("without a result"), text)
        XCTAssertEqual(bridge.requests.filter { $0.command == "replicate-apply" }.count, 1, "the run ends at the first one")
    }

    func testAnExitStatusWithoutAFatalLineIsMappedToItsKind() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        bridge.exitWithoutFatal = 6
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, "a 429 without a fatal line is held and retried like one with it")
        XCTAssertEqual(clock.slept.reduce(0, +), 60, accuracy: 0.001)

        let other = StubBridge(store: store, accountNames: bridge.accountNamesForTest)
        other.exitWithoutFatal = 2
        let again = ReplicateController(host: host, store: store, bridge: other, now: { Date(timeIntervalSince1970: 5_000) })
        again.preview()
        await again.waitUntilIdle()
        again.replicate()
        await again.waitUntilIdle()
        guard case let .failed(.message(text)) = again.state.phase else { return XCTFail("\(again.state.phase)") }
        XCTAssertTrue(text.contains("Sign in again"), text)
    }

    func testATrashListThatDoesNotMatchItsCountIsNeverConfirmable() async throws {
        bridge.malformedTrash = true
        controller.preview()
        await controller.waitUntilIdle()
        // The summary counts two removals; the file yielded one readable entry, so the list is not trusted.
        XCTAssertEqual(controller.plans[first.id]?.summary.trash, 2)
        XCTAssertEqual(controller.plans[first.id]?.removalsUnlisted, true)
        controller.confirmRemovals(for: first.id)
        XCTAssertFalse(controller.removalsConfirmed(for: first.id))
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try bridge.requests.filter { $0.command == "replicate-apply" }.map(json).first?["confirm_removals"] as? Bool, false)
    }

    func testAnAlbumListThatDoesNotMatchItsSummaryCannotBeConfirmedForTitleFills() async throws {
        bridge.titleAlbums = [("t5", "Holidays")]
        bridge.summaryTitleFillsExtra = 1
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[first.id]?.albumsUnlisted, true)
        controller.confirmTitleFills(for: first.id)
        XCTAssertFalse(controller.titleFillsConfirmed(for: first.id))
    }

    func testAConfirmationLapsesWhenTheNewPlanWouldTrashSomethingTheOwnerDidNotSee() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        bridge.afterFatal = { [bridge] in bridge?.firstTrash.append(("d9", "IMG_NEW.HEIC")) }
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmRemovals(for: first.id)
        controller.replicate()
        await controller.waitUntilIdle()

        let applies = try bridge.requests.filter { $0.command == "replicate-apply" }.map(json)
        XCTAssertEqual(applies.map { $0["confirm_removals"] as? Bool }, [true, false, false])
        XCTAssertEqual(controller.results[first.id]?.removalsConfirmed, false)
        XCTAssertEqual(controller.results[first.id]?.confirmationLapsed, true)
        XCTAssertTrue(host.logged.contains { $0.message.contains("did not confirm") && !$0.problem })
    }

    func testAShorterNewTrashListKeepsTheConfirmation() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        bridge.afterFatal = { [bridge] in bridge?.firstTrash.removeLast() }
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmRemovals(for: first.id)
        controller.replicate()
        await controller.waitUntilIdle()
        let applies = try bridge.requests.filter { $0.command == "replicate-apply" }.map(json)
        XCTAssertEqual(applies.map { $0["confirm_removals"] as? Bool }, [true, true, false])
        XCTAssertEqual(controller.results[first.id]?.confirmationLapsed, false)
    }

    func testAfterThreeRetriesTheRunFailsAsBefore() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        host.threads = 16
        bridge.applyFatal = (.rateLimit, "429")
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try appliedThreads(), [16, 8, 4, 2])
        guard case let .failed(.message(text)) = controller.state.phase else { return XCTFail("\(controller.state.phase)") }
        XCTAssertTrue(text.contains("slow down"))
        XCTAssertEqual(clock.slept.reduce(0, +), 60 + 120 + 240, accuracy: 0.001)
        XCTAssertTrue(controller.canPreview)
        XCTAssertNil(controller.applying)
    }

    func testThreadsNeverGoBelowOne() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        host.threads = 2
        bridge.applyFatal = (.rateLimit, "429")
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try appliedThreads(), [2, 1, 1, 1])
    }

    func testTheCountdownIsOnThePageAndStopEndsTheWait() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        bridge.applyFatal = (.rateLimit, "429")
        controller.preview()
        await controller.waitUntilIdle()
        var seen: ReplicateHold?
        clock.onSleep = { [unowned self] in
            seen = seen ?? controller.applying?.hold
            controller.stop()
        }
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(seen?.retry, 1)
        XCTAssertEqual(seen?.of, 3)
        XCTAssertEqual(seen?.threads, 2)
        XCTAssertEqual(seen?.until, Date(timeIntervalSince1970: 10_000 + 60))
        XCTAssertEqual(controller.state.phase, .failed(.stopped))
        XCTAssertEqual(bridge.requests.filter { $0.command == "replicate-apply" }.count, 1, "stopped before it tried again")
        XCTAssertEqual(clock.slept.count, 1)
    }

    func testOnlyTheTargetThatWasLimitedLosesThreads() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        host.threads = 6
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try appliedThreads(), [6, 3, 6])
    }

    func testNothingPrivateReachesTheTimelineDuringARateLimit() async throws {
        let clock = FakeClock()
        controller = controller(clock: clock)
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertTrue(host.logged.contains { $0.message.contains("slow down") })
        for line in host.logged.map(\.message) {
            for secret in ["alpha.reference", "bravo.target", "AUTH-", "IMG_"] { XCTAssertFalse(line.contains(secret), line) }
        }
    }

    // MARK: - Albums matched by title alone

    private func titleAlbumApplies() throws -> [Bool?] {
        try bridge.requests.filter { $0.command == "replicate-apply" }.map(json).map { $0["allow_title_fills"] as? Bool }
    }

    func testAlbumsMatchedByTitleAreSplitFromThosePairedEarlierAndFilledOnlyOnConfirmation() async throws {
        bridge.titleAlbums = [("t5", "Holidays"), ("t6", "Pets")]
        controller.preview()
        await controller.waitUntilIdle()
        let plan = try XCTUnwrap(controller.plans[first.id])
        XCTAssertEqual(plan.albumsPaired.map(\.title), ["Family"])
        XCTAssertEqual(plan.albumsTitleMatched.map(\.title), ["Holidays", "Pets"])
        XCTAssertEqual(plan.titleMatchedIDs, ["t5", "t6"])
        XCTAssertEqual(plan.albumsToCreate.map(\.title), ["Summer in Jibhi"])
        XCTAssertEqual(controller.plans[second.id]?.titleMatchedIDs, [])

        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try titleAlbumApplies(), [false, false], "an unconfirmed run sends false, explicitly")
        XCTAssertEqual(controller.results[first.id]?.totals.titleFillsUnconfirmed, 2)
        XCTAssertEqual(controller.results[first.id]?.titleFillsConfirmed, false)
    }

    func testTheConfirmationIsPerTargetAndSendsTrueOnlyForThatTarget() async throws {
        bridge.titleAlbums = [("t5", "Holidays")]
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertFalse(controller.titleFillsConfirmed(for: first.id))
        controller.confirmTitleFills(for: first.id)
        controller.confirmTitleFills(for: second.id)
        XCTAssertTrue(controller.titleFillsConfirmed(for: first.id))
        XCTAssertFalse(controller.titleFillsConfirmed(for: second.id), "nothing matched by title on the second account")
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try titleAlbumApplies(), [true, false])
        XCTAssertEqual(controller.results[first.id]?.titleFillsConfirmed, true)
        XCTAssertEqual(controller.results[first.id]?.totals.titleFillsUnconfirmed, 0)
        // Confirming title fills confirms no removal, and the reverse.
        let applies = try bridge.requests.filter { $0.command == "replicate-apply" }.map(json)
        XCTAssertEqual(applies.map { $0["confirm_removals"] as? Bool }, [false, false])
    }

    func testConfirmingRemovalsDoesNotAllowTitleFills() async throws {
        bridge.titleAlbums = [("t5", "Holidays")]
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmRemovals(for: first.id)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try titleAlbumApplies(), [false, false])
    }

    func testAConfirmationCanBeWithdrawn() async throws {
        bridge.titleAlbums = [("t5", "Holidays")]
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmTitleFills(for: first.id)
        controller.withdrawTitleFills(for: first.id)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try titleAlbumApplies(), [false, false])
    }

    func testANewPreviewClearsTheTitleConfirmation() async throws {
        bridge.titleAlbums = [("t5", "Holidays")]
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmTitleFills(for: first.id)
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertFalse(controller.titleFillsConfirmed(for: first.id))
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try titleAlbumApplies(), [false, false])
    }

    func testChoosingAnotherReferenceClearsTheTitleConfirmation() async throws {
        bridge.titleAlbums = [("t5", "Holidays")]
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmTitleFills(for: first.id)
        controller.chooseReference(second.id)
        XCTAssertFalse(controller.titleFillsConfirmed(for: first.id))
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertFalse(controller.titleFillsConfirmed(for: first.id))
    }

    func testAPlanFileThatCannotBeReadCannotBeConfirmedForTitleFills() async throws {
        bridge.writesPlanFile = false
        bridge.titleAlbums = [("t5", "Holidays")]
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmTitleFills(for: first.id)
        XCTAssertFalse(controller.titleFillsConfirmed(for: first.id))
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try titleAlbumApplies(), [false, false])
    }

    func testARateLimitRetryKeepsTheConfirmationWhenTheNewSetIsASubset() async throws {
        controller = controller(clock: FakeClock())
        bridge.titleAlbums = [("t5", "Holidays"), ("t6", "Pets")]
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        bridge.afterFatal = { [bridge] in bridge?.titleAlbums.removeLast() }
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmTitleFills(for: first.id)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try titleAlbumApplies(), [true, true, false])
        XCTAssertEqual(controller.results[first.id]?.titleFillsLapsed, false)
    }

    /// The re-plan after a 429 writes a plan the app cannot decode: the album list is empty
    /// there, which a set comparison alone reads as "nothing new". Nothing the owner did not
    /// see may be filled or removed, so both confirmations lapse.
    private func assertUnreadableReplanLapsesEveryConfirmation(_ corrupt: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        controller = controller(clock: FakeClock())
        bridge.titleAlbums = [("t5", "Holidays")]
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        bridge.afterFatal = { [bridge] in bridge?.planFileOverride = corrupt }
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmTitleFills(for: first.id)
        controller.confirmRemovals(for: first.id)
        controller.replicate()
        await controller.waitUntilIdle()
        // The first target's try, its retry, then the second target (which confirmed nothing).
        let applies = try bridge.requests.filter { $0.command == "replicate-apply" }.map(json)
        XCTAssertEqual(applies.map { $0["allow_title_fills"] as? Bool }, [true, false, false], file: file, line: line)
        XCTAssertEqual(applies.map { $0["confirm_removals"] as? Bool }, [true, false, false], file: file, line: line)
        XCTAssertEqual(controller.results[first.id]?.titleFillsLapsed, true, file: file, line: line)
        XCTAssertEqual(controller.results[first.id]?.confirmationLapsed, true, file: file, line: line)
    }

    func testARateLimitRetryDropsTheTitleFillsWhenTheNewPlanFileCannotBeDecoded() async throws {
        try await assertUnreadableReplanLapsesEveryConfirmation("this is not json")
    }

    func testARateLimitRetryDropsTheTitleFillsWhenOneAlbumEntryEmptiesTheList() async throws {
        // One entry that is not an object makes the decoder drop the whole list; the plan event still counts the title match.
        try await assertUnreadableReplanLapsesEveryConfirmation(#"{"v":1,"copy":[],"albums":[5],"removals":{"trash":[],"album":[],"albums_deleted":[],"alarm":false},"skipped":{},"summary":{}}"#)
    }

    func testARateLimitRetryDropsTheTitleFillsWhenTheNewAlbumListIsNull() async throws {
        try await assertUnreadableReplanLapsesEveryConfirmation(#"{"v":1,"copy":[],"albums":null,"removals":{"trash":[],"album":[],"albums_deleted":[],"alarm":false},"skipped":{},"summary":{}}"#)
    }

    func testARateLimitRetryDropsTheConfirmationWhenAnAlbumWasNotOnTheSheet() async throws {
        controller = controller(clock: FakeClock())
        bridge.titleAlbums = [("t5", "Holidays")]
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        bridge.afterFatal = { [bridge] in bridge?.titleAlbums.append(("t7", "Pets")) }
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmTitleFills(for: first.id)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try titleAlbumApplies(), [true, false, false])
        XCTAssertEqual(controller.results[first.id]?.titleFillsLapsed, true)
        XCTAssertEqual(controller.results[first.id]?.titleFillsConfirmed, false)
        XCTAssertTrue(host.logged.contains { $0.message.contains("did not confirm") && !$0.problem })
    }

    func testTheSameTitleOnAnotherAlbumIsNotCoveredBecauseIdsAreCompared() async throws {
        controller = controller(clock: FakeClock())
        bridge.titleAlbums = [("t5", "Holidays")]
        bridge.applyFatal = (.rateLimit, "429")
        bridge.applyFatalTimes = 1
        // The album the owner saw is gone and another one with the same title took its place.
        bridge.afterFatal = { [bridge] in bridge?.titleAlbums = [("t8", "Holidays")] }
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmTitleFills(for: first.id)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(try titleAlbumApplies(), [true, false, false])
        XCTAssertEqual(controller.results[first.id]?.titleFillsLapsed, true)
    }

    func testSharedAlbumsAreHeldAndListedAndNeverCountAsFills() async throws {
        bridge.heldAlbums = [("t9", "Family trip", 12)]
        bridge.referenceSharedAlbums = 3
        controller.preview()
        await controller.waitUntilIdle()
        let plan = try XCTUnwrap(controller.plans[first.id])
        XCTAssertEqual(plan.albumsHeld.map(\.title), ["Family trip"])
        XCTAssertEqual(plan.albumsHeld.map(\.wouldAdd), [12])
        XCTAssertEqual(plan.albumsHeld.map(\.held), [.targetShared])
        XCTAssertEqual(plan.albumsToFill.map(\.title), ["Family"], "the held album is in no fill list, only the paired one is")
        XCTAssertTrue(plan.titleMatchedIDs.isEmpty)
        XCTAssertEqual(plan.summary.albumsHeldShared, 1)
        XCTAssertEqual(controller.reads[reference.id]?.sharedAlbums, 3)
        for line in host.logged.map(\.message) { XCTAssertFalse(line.contains("Family trip"), line) }
        XCTAssertTrue(host.logged.contains { $0.message.contains("shared album") })
    }

    func testAnAlbumHeldForAnUntitledOneIsListedNotCreatedAndNamedNowhereButThePage() async throws {
        bridge.heldUntitledAlbums = [("Winter in Jibhi", 7)]
        controller.preview()
        await controller.waitUntilIdle()
        let plan = try XCTUnwrap(controller.plans[first.id])
        XCTAssertEqual(plan.albumsHeldUntitled.map(\.title), ["Winter in Jibhi"])
        XCTAssertEqual(plan.albumsHeldUntitled.map(\.wouldAdd), [7])
        XCTAssertEqual(plan.albumsHeldShared.count, 0)
        XCTAssertFalse(plan.albumsToCreate.contains { $0.title == "Winter in Jibhi" }, "the held album is not among those to create")
        XCTAssertFalse(plan.albumsToFill.contains { $0.title == "Winter in Jibhi" })
        XCTAssertEqual(plan.summary.albumsCreate, plan.albumsToCreate.count, "the bridge's count and the list agree, so the list stays confirmable")
        XCTAssertFalse(plan.albumsUnlisted)
        XCTAssertEqual(plan.summary.albumsHeldUntitled, 1)
        for line in host.logged.map(\.message) { XCTAssertFalse(line.contains("Winter in Jibhi"), line) }
        XCTAssertTrue(host.logged.contains { $0.message.contains("Replicate planned") && $0.message.contains("1 album not created because an untitled album") })
    }

    func testAHeldAlbumNoteSaysOnlyHowManyAndNeverWhich() {
        XCTAssertEqual(ReplicateController.heldAlbumsNote(shared: 0, untitled: 0, unknown: 0), "")
        XCTAssertEqual(ReplicateController.heldAlbumsNote(shared: 1, untitled: 0, unknown: 0), ", 1 shared album left alone")
        XCTAssertEqual(ReplicateController.heldAlbumsNote(shared: 2, untitled: 3, unknown: 1),
                       ", 2 shared albums left alone, 3 albums not created because an untitled album may be the same one, 1 album held for a reason this version does not know")
    }

    func testFailedFlagsAreCountedAndTheirNamesStayOutOfTheTimeline() async throws {
        bridge.flagFailures = [("secret-name.heic", "refused")]
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.results[first.id]?.totals.flagsFailed, 1)
        for line in host.logged.map(\.message) { XCTAssertFalse(line.contains("secret-name"), line) }
    }

    func testTitlesOfAlbumsMatchedByTitleStayOutOfTheTimeline() async throws {
        bridge.titleAlbums = [("t5", "Holidays")]
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmTitleFills(for: first.id)
        controller.replicate()
        await controller.waitUntilIdle()
        for line in host.logged.map(\.message) { XCTAssertFalse(line.contains("Holidays"), line) }
    }

    // MARK: - What the preview shows before anything runs

    func testTheAlbumTitlesAreReadFromThePlanFileAndStayOutOfTheTimeline() async throws {
        controller.preview()
        await controller.waitUntilIdle()
        let plan = try XCTUnwrap(controller.plans[first.id])
        XCTAssertEqual(plan.albumsToCreate.map(\.title), ["Summer in Jibhi"])
        XCTAssertEqual(plan.albumsToCreate.map(\.adds), [3])
        XCTAssertEqual(plan.albumsToFill.map(\.title), ["Family"])
        XCTAssertFalse(plan.albumsUnlisted)
        XCTAssertEqual(controller.plans[second.id]?.albums.map(\.title), ["Family"])
        XCTAssertEqual(controller.plans[second.id]?.albumsUnlisted, false)
        for line in host.logged.map(\.message) {
            for title in ["Jibhi", "Family"] { XCTAssertFalse(line.contains(title), line) }
        }
    }

    func testAPlanFileThatCannotBeReadSaysSoRatherThanListingNothing() async throws {
        bridge.writesPlanFile = false
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[first.id]?.albumsUnlisted, true)
    }

    func testWhatThePlanHeldBackAndTheReadsCountsReachThePage() async throws {
        bridge.planHeld = ReplicatePlanHeld(removals: .sourceIncomplete, albumCreate: .targetIncomplete)
        bridge.snapshotLocked = 4
        bridge.snapshotUndecoded = 2
        controller.preview()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.plans[first.id]?.held, ReplicatePlanHeld(removals: .sourceIncomplete, albumCreate: .targetIncomplete))
        XCTAssertEqual(controller.reads[reference.id]?.locked, 4)
        XCTAssertEqual(controller.reads[reference.id]?.undecoded, 2)
        XCTAssertEqual(controller.reads[reference.id]?.complete, false)
        XCTAssertTrue(host.logged.contains { $0.message.contains("removals held back") && !$0.problem })
    }

    func testAPlanTheBridgeRefusesMeansPreviewAgain() async throws {
        bridge.applyFatal = (.request, "the plan does not belong to these snapshots")
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        guard case let .failed(.message(text)) = controller.state.phase else { return XCTFail("\(controller.state.phase)") }
        XCTAssertTrue(text.contains("Preview again"))
        XCTAssertFalse(text.contains("bad request"), "not shown as a crash")
        XCTAssertEqual(bridge.requests.filter { $0.command == "replicate-apply" }.count, 1, "no retry")
        XCTAssertTrue(controller.canPreview)
    }

    // MARK: - Albums that failed

    func testAFailedAlbumIsCountedShownAndItsTitleStaysOutOfTheTimeline() async throws {
        bridge.albumFailures = [("Summer in Jibhi", "400 Bad Request")]
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertEqual(controller.state.phase, .finished, "an album failure does not end the run")
        let result = try XCTUnwrap(controller.results[first.id])
        XCTAssertEqual(result.totals.albumsFailed, 1)
        XCTAssertEqual(result.failedAlbums, [ReplicateFailedAlbum(title: "Summer in Jibhi", message: "400 Bad Request")])
        XCTAssertEqual(controller.results[second.id]?.failedAlbums, [])
        XCTAssertTrue(host.logged.contains { $0.message.contains("1 album failed") })
        for line in host.logged.map(\.message) { XCTAssertFalse(line.contains("Jibhi"), line) }
    }

    // MARK: - Progress, the timeline

    func testProgressAndTheTransferRateComeFromTheEvents() async throws {
        bridge.holdApply = true
        bridge.applyProgress = [(.copy, 3, 10, 3_000_000, 1_000_000), (.copy, 6, 10, 9_000_000, 5_000_000)]
        var clock = Date(timeIntervalSince1970: 100)
        controller = ReplicateController(host: host, store: store, bridge: bridge, now: { defer { clock += 2 }; return clock })
        controller.preview()
        await controller.waitUntilIdle()
        controller.replicate()
        await waitForApply()
        // The stub plays the progress events, then holds until stopped.
        let progress = try XCTUnwrap(controller.applying)
        XCTAssertEqual(progress.phase, .copy)
        XCTAssertEqual(progress.done, 6)
        XCTAssertEqual(progress.total, 10)
        XCTAssertEqual(progress.bytesDown, 9_000_000)
        XCTAssertEqual(progress.bytesUp, 5_000_000)
        XCTAssertEqual(progress.rateDown, "3.0 MB/s")
        XCTAssertEqual(progress.rateUp, "2.0 MB/s")
        XCTAssertEqual(progress.account, first.title)
        controller.stop()
        await controller.waitUntilIdle()
    }

    func testNothingPrivateReachesTheTimeline() async throws {
        bridge.applyFailures = [("IMG_SECRET_BIRTHDAY.HEIC", "503")]
        controller.preview()
        await controller.waitUntilIdle()
        controller.confirmRemovals(for: first.id)
        controller.replicate()
        await controller.waitUntilIdle()
        XCTAssertFalse(host.logged.isEmpty)
        for line in host.logged.map(\.message) {
            // The raw redactor is not in play here: what the controller writes must already be clean.
            for secret in ["alpha.reference", "bravo.target", "charlie.target", "AUTH-", "IMG_", "Birthday", "Trip", "Old trip"] {
                XCTAssertFalse(line.contains(secret), "\(secret) in: \(line)")
            }
        }
        XCTAssertTrue(host.logged.contains { $0.message.contains("b***@example.com") })
        // The failed file is on the page, by name, for the owner.
        XCTAssertEqual(controller.results[first.id]?.failures.first?.name, "IMG_SECRET_BIRTHDAY.HEIC")
    }
}

// MARK: - Stand-ins

@MainActor
final class StubHost: ReplicateHost {
    var accounts: [BackupAccount]
    var credentials: [String: String]
    var referenceChoice: String?
    var threads = 4
    var backupRunning = false
    /// Names what else holds the accounts; a backup when only `backupRunning` is set.
    var busyWith: String?
    var logged: [(category: EventCategory, message: String, problem: Bool)] = []
    /// Runs on every timeline line: a test presses Stop at an exact point of a run.
    var onLog: ((String) -> Void)?

    init(accounts: [BackupAccount], credentials: [String: String]) {
        self.accounts = accounts
        self.credentials = credentials
    }

    var replicateAccounts: [BackupAccount] { accounts }
    var replicateCredentialAccounts: Set<String> { Set(credentials.keys) }
    func replicateCredential(for id: String) -> String? { credentials[id] }
    var replicateReferenceChoice: String? {
        get { referenceChoice }
        set { referenceChoice = newValue }
    }
    var replicateThreads: Int { threads }
    var backupChoice: AccountsChoice = .all
    var targetsOff: Set<String> = []
    var replicateBackupChoice: AccountsChoice { backupChoice }
    var replicateTargetsOff: Set<String> {
        get { targetsOff }
        set { targetsOff = newValue }
    }
    var replicateBusyWith: String? { busyWith ?? (backupRunning ? "A backup" : nil) }

    func log(_ category: EventCategory, _ message: String, problem: Bool) {
        logged.append((category, message, problem))
        onLog?(message)
    }
}

/// Plays the bridge: answers each request with the events the contract
/// describes and writes the files the real bridge would (snapshot and plan),
/// which the controller reads back.
@MainActor
final class StubBridge: ReplicateBridge {
    private(set) var requests: [BridgeRequest] = []
    var terminated = false
    var holdApply = false
    var writesPlanFile = true
    /// Snapshots that end in a 429 before any apply, i.e. during the preview.
    var previewSnapshotRateLimits = 0
    /// Written instead of the plan file the stub would build, for the first target only.
    var planFileOverride: String?
    /// The first target's preview counts, in place of the stub's usual ones.
    var summaryOverride: ReplicatePlanSummary?
    var secondHasWork = true
    var launchError: String?
    var applyFatal: (FatalKind, String)?
    /// How many applies end in `applyFatal` before one goes through.
    var applyFatalTimes = Int.max
    /// Runs after a fatal, to change what the next plan finds.
    var afterFatal: (@MainActor () -> Void)?
    var firstTrash: [(String, String)] = [("d7", "IMG_2.HEIC"), ("d8", "IMG_9.HEIC")]
    var albumFailures: [(String, String)] = []
    var planHeld = ReplicatePlanHeld()
    var snapshotLocked = 0
    var snapshotUndecoded = 0
    /// Existing albums of the first target the plan would fill by title alone (id, title).
    var titleAlbums: [(String, String)] = []
    /// Albums of the first target held back because they hold other people's photos (id, title, would add).
    var heldAlbums: [(String, String, Int)] = []
    /// Reference albums the bridge did not create because an untitled album may be the same one: (title, would add).
    var heldUntitledAlbums: [(String, Int)] = []
    var flagFailures: [(String, String)] = []
    var referenceSharedAlbums = 0
    /// Events a try emits before its fatal, as a bridge does while it works.
    var eventsBeforeFatal: [BridgeEvent] = []
    /// Snapshots after the first apply that end in a 429 before one goes through.
    var snapshotRateLimits = 0
    /// An apply that exits 0 and never says `replicate_done`.
    var omitDone = false
    /// Reads of a target after its apply that hold no items.
    var emptyReadBack = false
    /// Added to the copies `replicate_done` counts, beyond those it reported one by one.
    var doneCopiedExtra = 0
    /// An apply that ends with this exit status and no `fatal` line.
    var exitWithoutFatal: Int32?
    /// A plan file whose second trash entry cannot be read, though the summary counts two.
    var malformedTrash = false
    /// The summary claims more title-matched albums than the file lists.
    var summaryTitleFillsExtra = 0
    private var fatalsFired = 0
    var applyFailures: [(String, String)] = []
    var applyProgress: [(ReplicatePhase, Int64, Int64, Int64, Int64)] = []

    private let store: ReplicateStore
    private let accountNames: [String: String]
    var accountNamesForTest: [String: String] { accountNames }
    private var held: CheckedContinuation<Void, Never>?
    /// Targets whose apply finished; a test may add one to make its next plan find nothing.
    var applied: Set<String> = []

    init(store: ReplicateStore, accountNames: [String: String]) {
        self.store = store
        self.accountNames = accountNames
    }

    func terminate() {
        terminated = true
        held?.resume()
        held = nil
    }

    func run(_ request: BridgeRequest, onEvent: (BridgeEvent) -> Void) async throws -> Int32 {
        if let launchError { throw BridgeProcess.LaunchError(errorDescription: launchError) }
        requests.append(request)
        switch request.command {
        case "snapshot":
            if previewSnapshotRateLimits > 0 {
                previewSnapshotRateLimits -= 1
                onEvent(.fatal(kind: .rateLimit, message: "429"))
                return 6
            }
            if snapshotRateLimits > 0, requests.contains(where: { $0.command == "replicate-apply" }) {
                snapshotRateLimits -= 1
                onEvent(.fatal(kind: .rateLimit, message: "429"))
                return 6
            }
            let who = accountNames[request.out ?? ""] ?? "?"
            // Every item of the second read of the first target carries a charge on one of two copies.
            let charged = who == "first" && requests.filter({ $0.command == "snapshot" }).count > 3
            let empty = emptyReadBack && requests.contains { $0.command == "replicate-apply" }
            try (empty ? #"{"v":1,"complete":true,"items":{},"albums":{}}"# : snapshotFile(who: who, charged: charged)).write(to: URL(fileURLWithPath: request.out!), atomically: true, encoding: .utf8)
            onEvent(.snapshotProgress(pages: 2, items: 5))
            var report = SnapshotReport()
            report.items = who == "reference" ? 10 : 6
            report.albums = 2
            report.locked = snapshotLocked
            report.undecoded = snapshotUndecoded
            report.sharedAlbums = who == "reference" ? referenceSharedAlbums : 0
            report.complete = snapshotUndecoded == 0
            onEvent(.snapshot(report))
            return 0
        case "replicate-plan":
            let target = request.target ?? ""
            let isSecond = target == store.snapshotURL(account: GoogleSignIn.normalizedEmail("charlie.target@example.com")).path
            // Planned again after its apply finished: nothing is left to do.
            let fresh = applied.contains(target)
            let summary = fresh ? ReplicatePlanSummary() : (isSecond ? nil : summaryOverride) ?? planSummary(second: isSecond)
            if writesPlanFile {
                let text = !isSecond && !fresh ? planFileOverride ?? planFile(second: isSecond, fresh: fresh) : planFile(second: isSecond, fresh: fresh)
                try text.write(to: URL(fileURLWithPath: request.out!), atomically: true, encoding: .utf8)
            }
            onEvent(.plan(summary: summary, skipped: ReplicatePlanSkipped(), alarm: false, path: request.out ?? "", held: planHeld))
            return 0
        case "replicate-apply":
            for (phase, done, total, down, up) in applyProgress {
                onEvent(.replicateProgress(phase: phase, done: done, total: total, bytesDown: down, bytesUp: up))
            }
            if let exitWithoutFatal {
                self.exitWithoutFatal = nil
                return exitWithoutFatal
            }
            if holdApply {
                await withCheckedContinuation { held = $0 }
                onEvent(.stopped)
                return BridgeProtocol.stoppedStatus
            }
            if let applyFatal, fatalsFired < applyFatalTimes {
                fatalsFired += 1
                // The copies made before a limit are reported as they happen.
                onEvent(.replicateItem(dedup: "d1", mediaKey: "k1", existing: false))
                for event in eventsBeforeFatal { onEvent(event) }
                onEvent(.fatal(kind: applyFatal.0, message: applyFatal.1))
                afterFatal?()
                return applyFatal.0 == .rateLimit ? 6 : 1
            }
            let isFirst = request.authData == "AUTH-FIRST"
            for (name, message) in applyFailures where isFirst {
                onEvent(.replicateItemFailed(dedup: "zz", name: name, message: message, retryable: true))
            }
            onEvent(.replicateItem(dedup: "d1", mediaKey: "k1", existing: false))
            onEvent(.replicateItem(dedup: "d2", mediaKey: "k2", existing: false))
            for (title, message) in albumFailures where isFirst {
                onEvent(.replicateAlbumFailed(source: "s1", title: title, message: message, retryable: false))
            }
            var totals = ReplicateTotals()
            totals.albumsFailed = isFirst ? albumFailures.count : 0
            totals.copied = (isFirst ? 2 : 1) + doneCopiedExtra
            totals.failed = isFirst ? applyFailures.count : 0
            totals.trashed = request.confirmRemovals == true ? 2 : 0
            if isFirst {
                for (name, message) in flagFailures { onEvent(.replicateFlagFailed(dedup: "ff", name: name, count: 1, message: message, retryable: false)) }
                totals.flagsFailed = flagFailures.count
                totals.titleFillsUnconfirmed = request.allowTitleFills == true ? 0 : titleAlbums.count
            }
            if !omitDone { onEvent(.replicateDone(totals)) }
            applied.insert(request.target ?? "")
            return 0
        default:
            return 4
        }
    }

    private func planSummary(second: Bool) -> ReplicatePlanSummary {
        var summary = ReplicatePlanSummary()
        if second && !secondHasWork { return summary }
        summary.copy = 2
        summary.copyBytes = 2_048
        summary.albumsFill = 1
        summary.albumAdds = 2
        summary.trash = second ? 0 : firstTrash.count
        if !second {
            summary.titleFills = titleAlbums.count + summaryTitleFillsExtra
            summary.albumsFill += titleAlbums.count
            summary.albumsHeldShared = heldAlbums.count
            summary.albumsHeldUntitled = heldUntitledAlbums.count
            summary.albumsCreate = 1
        }
        return summary
    }

    private func planFile(second: Bool, fresh: Bool) -> String {
        let trash = firstTrash.map { #"{"dedup":"\#($0.0)","name":"\#($0.1)"}"# }.joined(separator: ",")
        let broken = #"{"dedup":"d7","name":"IMG_2.HEIC"},{"dedup":9}"#
        let removals = second || fresh ? #"{"trash":[],"album":[],"albums_deleted":[],"alarm":false}"#
            : #"{"trash":[\#(malformedTrash ? broken : trash)],"album":[{"source":"a","target":"b","title":"Trip","dedup":"d7","name":"IMG_2.HEIC"}],"albums_deleted":["Old trip"],"alarm":false}"#
        var entries = [#"{"source":"s1","title":"Summer in Jibhi","target":null,"matched":"new","add":["d1","d2","d3"],"partial":false}"#,
                       #"{"source":"s2","title":"Family","target":"t2","matched":"ledger","add":["d4"],"partial":false}"#,
                       #"{"source":"s3","title":"Nothing to add","target":"t3","matched":"ledger","add":[],"partial":false}"#]
        for (id, title) in titleAlbums {
            entries.append(#"{"source":"s-\#(id)","title":"\#(title)","target":"\#(id)","matched":"title","held":null,"add":["d5","d6"],"partial":false}"#)
        }
        for (id, title, would) in heldAlbums {
            entries.append(#"{"source":"s-\#(id)","title":"\#(title)","target":"\#(id)","matched":"ledger","held":"target_shared","add":[],"would_add":\#(would),"partial":false}"#)
        }
        for (title, would) in heldUntitledAlbums {
            entries.append(#"{"source":"s-\#(title)","title":"\#(title)","target":null,"matched":"new","held":"target_untitled","add":[],"would_add":\#(would),"partial":false}"#)
        }
        // The second target's one fill, as its counts say.
        let albums = second ? (secondHasWork && !fresh ? "[" + entries[1] + "]" : "[]") : "[" + entries.joined(separator: ",") + "]"
        return #"{"v":1,"copy":[],"albums":\#(albums),"removals":\#(removals),"skipped":{},"summary":{}}"#
    }

    private func snapshotFile(who: String, charged: Bool) -> String {
        let q1 = charged ? 4096 : 0
        return #"{"v":1,"complete":true,"items":{"d1":{"k":"k1","n":"IMG_1.HEIC","s":1,"t":0,"a":0,"f":0,"x":0,"q":\#(q1)},"d2":{"k":"k2","n":"IMG_2.HEIC","s":1,"t":0,"a":0,"f":0,"x":0,"q":0}},"albums":{}}"#
    }
}
