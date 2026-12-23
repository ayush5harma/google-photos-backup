import AppKit
@testable import PhotosBackup
import PhotosBackupCore
import SwiftUI
import XCTest

/// The Replicate page drawn from made-up data in the three states the
/// fixtures show, and its warning sheet. Like the other view tests these
/// measure what AppKit would size a window to; the images themselves come
/// from `SNAPSHOT_FIXTURE=1 scripts/snapshots.sh <dir> replicate`.
@MainActor
final class ReplicateViewTests: XCTestCase {
    private let reference = BackupAccount(id: "ref@example.com", email: "ref@example.com", stateFile: "a", addedAt: .distantPast, storageChecked: true)
    private let target = BackupAccount(id: "target@example.com", email: "target@example.com", stateFile: "b", addedAt: .distantPast, storageChecked: true)
    private let waiting = BackupAccount(id: "new@example.com", email: "new@example.com", stateFile: "c", addedAt: .distantPast, storageChecked: false)

    /// The controller holds its host unowned, as it does the model.
    private var hosts: [StubHost] = []

    private func controller(_ accounts: [BackupAccount]) -> ReplicateController {
        let host = StubHost(accounts: accounts, credentials: Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, "AUTH") }))
        hosts.append(host)
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("replicate-view-\(UUID().uuidString)")
        return ReplicateController(host: host, store: ReplicateStore(supportDirectory: support),
                                   bridge: StubBridge(store: ReplicateStore(supportDirectory: support), accountNames: [:]))
    }

    private func plan(trash: Int, alarm: Bool = false) -> ReplicateTargetPlan {
        var summary = ReplicatePlanSummary()
        summary.copy = 10; summary.copyBytes = 4_000_000; summary.albumsCreate = 1; summary.trash = trash
        let entries = (0..<trash).map { ReplicateRemovals.TrashEntry(dedup: "d\($0)", name: "IMG_\($0).HEIC") }
        return ReplicateTargetPlan(summary: summary, skipped: ReplicatePlanSkipped(), alarm: alarm,
                                   removals: ReplicateRemovals(trash: entries, alarm: alarm))
    }

    private func size(_ view: some View, width: CGFloat) -> CGSize {
        // Height 0, as AppKit proposes for a window's minimum (see ConnectedDeviceGuidanceTests).
        NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 0))
    }

    /// The share of pixels that differ from the page background: a page that
    /// drew blank (the 2026-10-26 failure) has none.
    private func ink(_ view: some View, size: CGSize) -> Double {
        let hosting = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        hosting.frame = CGRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return 0 }
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        guard let background = bitmap.colorAt(x: 1, y: 1) else { return 0 }
        var different = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) where bitmap.colorAt(x: x, y: y) != background { different += 1 }
        }
        return Double(different) / Double((bitmap.pixelsHigh / 2) * (bitmap.pixelsWide / 2))
    }

    func testEveryStateDrawsSomething() {
        let accounts = [reference, target, waiting]
        // Before a preview, with an account that is not a target.
        let start = controller(accounts)
        start.applyFixture(stage: .idle)
        // A plan with a removal warning, one target confirmed.
        let planned = controller(accounts)
        planned.applyFixture(stage: .planned, plans: [target.id: plan(trash: 12, alarm: true)], confirm: [target.id])
        // Replicated and checked again.
        let finished = controller(accounts)
        var totals = ReplicateTotals()
        totals.copied = 9
        finished.applyFixture(stage: .finished, plans: [target.id: plan(trash: 0)],
                              results: [target.id: ReplicateTargetResult(totals: totals, left: ReplicatePlanSummary(), charge: ReplicateCharge())])
        // The reference read was incomplete, with items the read could not use.
        let incomplete = controller(accounts)
        var read = SnapshotReport()
        read.items = 100; read.albums = 4; read.untitled = 2; read.unhashed = 5; read.complete = false
        incomplete.applyFixture(stage: .planned, plans: [target.id: plan(trash: 0)], reads: [reference.id: read])
        // A rate-limit hold, with the countdown.
        let holding = controller(accounts)
        var progress = ReplicateApplyProgress(account: target.title, index: 1, count: 1, done: 5, total: 10, bytesDown: 5_000_000, bytesUp: 4_000_000, threads: 8)
        progress.rateDown = "3.0 MB/s"
        progress.hold = ReplicateHold(until: Date().addingTimeInterval(60), retry: 1, of: 3, threads: 4)
        holding.applyFixture(stage: .planned, plans: [target.id: plan(trash: 0)], running: progress)
        // Fewer than two accounts, and no target at all: the empty states.
        let single = controller([reference])
        let noTarget = controller([reference, waiting])

        let page = CGSize(width: 760, height: 1_800)
        var inks: [String: Double] = [:]
        for (name, view) in [("start", start), ("planned", planned), ("finished", finished), ("incomplete", incomplete), ("holding", holding), ("single", single), ("noTarget", noTarget)] {
            inks[name] = ink(ReplicateView(replicate: view), size: page)
            XCTAssertGreaterThan(inks[name] ?? 0, 0.02, "\(name) drew almost nothing")
            // Never a minimum taller than a screen: the page scrolls.
            XCTAssertLessThan(size(ReplicateView(replicate: view), width: 0).height, 1_400, name)
        }
        // A plan puts more on the page than the page before the preview.
        XCTAssertGreaterThan(inks["planned"] ?? 0, inks["start"] ?? 1)
        XCTAssertGreaterThan(inks["finished"] ?? 0, inks["start"] ?? 1)
        // The incomplete read adds its banner and counts to the same plan.
        XCTAssertGreaterThan(inks["incomplete"] ?? 0, 0.02)
    }

    func testTheEmptyStatesSayWhyAndTheTargetRulesAreVisible() {
        XCTAssertEqual(controller([reference]).eligibility.blocked, .needsTwoAccounts)
        let noTarget = controller([reference, waiting])
        XCTAssertEqual(noTarget.eligibility.blocked, .noTarget)
        XCTAssertEqual(noTarget.eligibility.excluded.map(\.reason), [.storageNotChecked])
        XCTAssertFalse(noTarget.canPreview)
    }

    /// The wording follows what the bridge sends: each wire reason, decoded as the app
    /// decodes a plan event, gives its own sentence, and a reason this app does not know
    /// still says that the step was held.
    func testTheHeldBackMessagesFollowTheWireReasonTheBridgeSends() throws {
        func held(_ json: String) throws -> ReplicatePlanHeld {
            let line = #"{"type":"plan","v":1,"summary":{},"skipped":{},"alarm":false,"path":"/p","held":"# + json + "}"
            guard case let .plan(_, _, _, _, held) = try BridgeEvent.decode(Data(line.utf8)) else { throw XCTSkip("not a plan") }
            return held
        }
        let incomplete = try XCTUnwrap(held(#"{"album_create":"target_incomplete"}"#).albumCreate)
        let untitled = try XCTUnwrap(held(#"{"album_create":"target_untitled"}"#).albumCreate)
        let newer = try XCTUnwrap(held(#"{"album_create":"something newer"}"#).albumCreate)
        let texts = [incomplete, untitled, newer].map(ReplicateView.albumCreateHeld)
        XCTAssertEqual(Set(texts).count, 3, "three different reasons, three different sentences")
        XCTAssertTrue(texts[0].contains("could not all be read"))
        XCTAssertTrue(texts[1].contains("without a title"))
        for text in texts { XCTAssertTrue(text.hasPrefix("No albums will be created on this account in this run"), text) }
        XCTAssertEqual(try held(#"{"removals":"source_incomplete"}"#).removals, .sourceIncomplete)
        XCTAssertNotNil(try held(#"{"removals":"something newer"}"#).removals, "still held, still said")
        XCTAssertTrue(ReplicateView.removalsHeld.contains("nothing to confirm"))
        XCTAssertNil(try held("null").removals)
    }

    // MARK: - Albums held because an untitled album may be the same one

    private func planHoldingAlbums(_ held: [ReplicatePlanAlbum.Held]) -> ReplicateTargetPlan {
        var plan = plan(trash: 0)
        plan.albums = [ReplicatePlanAlbum(title: "Trip", creates: true, adds: 3)]
            + held.enumerated().map { ReplicatePlanAlbum(title: "Held \($0.offset)", creates: true, adds: 0, matched: .new, held: $0.element, wouldAdd: 7) }
        return plan
    }

    func testEachKindOfHeldAlbumIsListedUnderItsOwnReasonAndNoneIsCreated() {
        let plan = planHoldingAlbums([.targetUntitled, .targetShared, .other, .targetUntitled])
        XCTAssertEqual(plan.albumsHeldUntitled.map(\.title), ["Held 0", "Held 3"])
        XCTAssertEqual(plan.albumsHeldShared.map(\.title), ["Held 1"])
        XCTAssertEqual(plan.albumsHeldUnknown.map(\.title), ["Held 2"], "a hold this app does not know is still a hold")
        XCTAssertEqual(plan.albumsHeld.count, 4)
        XCTAssertEqual(plan.albumsToCreate.map(\.title), ["Trip"], "only an album that will really be created is counted to create")
        XCTAssertTrue(plan.albumsToFill.isEmpty)
    }

    func testTheUntitledHoldExplainsItselfAndTheUnknownOneSaysItIsUnknown() {
        XCTAssertEqual(ReplicateView.heldUntitledNote,
                       "Not created: an album without a title on this account already holds some of these photos, so it may be the same album. Give that album a title in Google Photos, or remove it, and preview again.")
        XCTAssertTrue(ReplicateView.heldUnknownLine(2).contains("2 albums are held back"))
        XCTAssertTrue(ReplicateView.heldUnknownLine(1).contains("1 album is held back"))
        XCTAssertTrue(ReplicateView.heldUnknownLine(1).contains("nothing is created or added"))
    }

    func testThePlanWideLineAppearsOnlyForThePlanWideHoldNotForAnAlbumHeldOnItsOwn() {
        // The per-album hold sets no plan-wide one, so the page has no "No albums will be created" line for it.
        let plan = planHoldingAlbums([.targetUntitled])
        XCTAssertNil(plan.held.albumCreate)
        XCTAssertTrue(ReplicateView.albumCreateHeld(.targetUntitled).hasPrefix("No albums will be created on this account in this run"),
                      "an older bridge's plan-wide hold still says so")
    }

    func testAlbumsHeldThisWayAreWorkDeliberatelyNotDoneButAreSaidInTheFinishedReading() {
        var left = ReplicatePlanSummary()
        left.albumsHeldUntitled = 2; left.albumsHeldShared = 1
        XCTAssertTrue(left.isEmpty, "never 'Some work left', as for the shared albums")
        let reading = ReplicateView.leftReading(left)
        XCTAssertTrue(reading.hasPrefix("Checked again: nothing is left to do."))
        XCTAssertTrue(reading.contains("2 albums were not created on purpose"))
        XCTAssertTrue(reading.contains("preview again"))
        // Beside real work left, both are said.
        left.copy = 4
        let both = ReplicateView.leftReading(left)
        XCTAssertTrue(both.contains("left to do, 4 photos to copy"))
        // One of a thing reads as one (the first real run showed "1 albums to create or fill").
        var single = ReplicatePlanSummary()
        single.copy = 1; single.albumsFill = 1; single.archive = 1; single.trash = 1; single.albumRemovals = 1
        XCTAssertEqual(ReplicateView.leftReading(single),
                       "Checked again: left to do, 1 photo to copy, 1 album to create or fill, 1 archive or favourite change, 1 removal, 1 album removal to do by hand. Preview again to continue.")
        XCTAssertTrue(both.contains("2 albums were not created on purpose"))
        // Nothing held, nothing added to the sentence.
        XCTAssertEqual(ReplicateView.leftReading(ReplicatePlanSummary()), "Checked again: nothing is left to do.")
        var one = ReplicatePlanSummary()
        one.albumsHeldUntitled = 1
        XCTAssertTrue(ReplicateView.leftReading(one).contains("1 album was not created on purpose"))
    }

    func testAnAlbumHeldForAnUntitledOneDrawsItsListAndNote() {
        let accounts = [reference, target]
        let without = controller(accounts)
        without.applyFixture(stage: .planned, plans: [target.id: planHoldingAlbums([])])
        let held = controller(accounts)
        held.applyFixture(stage: .planned, plans: [target.id: planHoldingAlbums([.targetUntitled])])
        let page = CGSize(width: 760, height: 1_200)
        XCTAssertGreaterThan(ink(ReplicateView(replicate: held), size: page), ink(ReplicateView(replicate: without), size: page))
    }

    func testTheSnapshotFixtureHoldsOneAlbumAsUntitledAndRenders() {
        let plan = SnapshotFixture.familyReplicatePlan()
        XCTAssertEqual(plan.albumsHeldUntitled.map(\.title), ["Summer in Jibhi"])
        XCTAssertEqual(plan.summary.albumsHeldUntitled, 1)
        XCTAssertEqual(plan.albumsToCreate.count, plan.summary.albumsCreate, "the fixture's count of albums to create leaves the held one out")
        let controller = controller([reference, target])
        controller.applyFixture(stage: .planned, plans: [target.id: plan])
        XCTAssertGreaterThan(ink(ReplicateView(replicate: controller), size: CGSize(width: 820, height: 1_700)), 0.02)
    }

    func testAPlanWithAlbumTitlesDrawsMoreThanThePlanWithout() {
        let accounts = [reference, target]
        var withTitles = plan(trash: 0)
        withTitles.albums = [ReplicatePlanAlbum(title: "Family", creates: false, adds: 38), ReplicatePlanAlbum(title: "Trip", creates: true, adds: 3)]
        let without = controller(accounts)
        without.applyFixture(stage: .planned, plans: [target.id: plan(trash: 0)])
        let listed = controller(accounts)
        listed.applyFixture(stage: .planned, plans: [target.id: withTitles])
        let page = CGSize(width: 760, height: 1_200)
        XCTAssertGreaterThan(ink(ReplicateView(replicate: listed), size: page), ink(ReplicateView(replicate: without), size: page))
    }

    func testTheConfirmingActionIsOneStringWithTheNumberAndTheAccountForAnyCount() {
        XCTAssertEqual(RemovalWarningSheet.confirmTitle(count: 12, account: "jane@example.com"), "Move 12 items to the trash on jane@example.com")
        XCTAssertEqual(RemovalWarningSheet.confirmTitle(count: 1, account: "jane@example.com"), "Move 1 item to the trash on jane@example.com")
        XCTAssertEqual(RemovalWarningSheet.confirmTitle(count: 1_204, account: "x"), "Move 1,204 items to the trash on x")
    }

    func testTheWarningSheetHasABoundedSizeWhateverTheNumberOfRemovals() {
        for count in [0, 3, 5_000] {
            let sheet = RemovalWarningSheet(accountTitle: "jane@example.com", plan: plan(trash: count), onConfirm: {}, onCancel: {})
            let fit = size(sheet, width: 560)
            XCTAssertLessThan(fit.height, 900, "\(count) removals")
            XCTAssertGreaterThan(fit.height, 300, "\(count) removals")
            XCTAssertGreaterThan(ink(sheet, size: CGSize(width: 560, height: 560)), 0.02, "\(count) removals")
        }
    }

    // MARK: - Albums matched by title

    private func planWithAlbums() -> ReplicateTargetPlan {
        var plan = plan(trash: 0)
        plan.albums = [ReplicatePlanAlbum(title: "Family", creates: false, adds: 38, target: "t1", matched: .ledger),
                       ReplicatePlanAlbum(title: "School", creates: false, adds: 14, target: "t3", matched: .title),
                       ReplicatePlanAlbum(title: "Holidays", creates: false, adds: 6, target: "t4", matched: .title),
                       ReplicatePlanAlbum(title: "Grandparents", creates: false, adds: 0, target: "t5", matched: .ledger, held: .targetShared, wouldAdd: 23)]
        return plan
    }

    func testTheSheetButtonStatesTheNumberAndTheAccountThatAreStoredAndSent() {
        let plan = planWithAlbums()
        // The number on the button is the number of ids a confirmation stores, which is what the run is allowed to fill.
        XCTAssertEqual(plan.albumsTitleMatched.count, 2)
        XCTAssertEqual(plan.titleMatchedIDs.count, plan.albumsTitleMatched.count)
        XCTAssertEqual(TitleFillSheet.confirmTitle(count: plan.titleMatchedIDs.count, account: "jane@example.com"), "Add to these 2 albums on jane@example.com")
        XCTAssertEqual(TitleFillSheet.confirmTitle(count: 1, account: "jane@example.com"), "Add to this album on jane@example.com")
        XCTAssertEqual(TitleFillSheet.confirmTitle(count: 1_204, account: "x"), "Add to these 1,204 albums on x")
    }

    func testAHeldAlbumIsNeverOnTheConfirmationSheetOrAmongThePairedOnes() {
        let plan = planWithAlbums()
        XCTAssertEqual(plan.albumsHeld.map(\.title), ["Grandparents"])
        XCTAssertEqual(plan.albumsTitleMatched.map(\.title), ["School", "Holidays"])
        XCTAssertEqual(plan.albumsPaired.map(\.title), ["Family"])
        XCTAssertEqual(plan.titleMatchedIDs, ["t3", "t4"])
    }

    func testThePageSaysWhatNeverRunsTogetherAndWhatNeedsConfirming() {
        for what in ["a backup", "an iCloud import", "a Messages scan"] { XCTAssertTrue(ReplicateView.neverTogether.contains(what), what) }
        XCTAssertTrue(ReplicateView.neverTogether.contains("they do not start while it runs"))
        XCTAssertTrue(ReplicateView.albumsRule.contains("only when you confirm"))
        XCTAssertTrue(ReplicateView.albumsRule.contains("never filled"))
        // Both outcomes of a shared album, not only the one that applies to title matches.
        XCTAssertTrue(ReplicateView.albumsRule.contains("a private album is made instead"))
        XCTAssertTrue(ReplicateView.albumsRule.contains("paired earlier is left alone and nothing is created"))
    }

    func testTheWordsDoNotImplyAnAlbumAReplicateFilledCanNotBecomeShared() {
        XCTAssertTrue(ReplicateView.pairedAlbumsNote.contains("keeps adding"))
        // A paired album shared later is held from the next preview on; what went in before is shared.
        XCTAssertTrue(ReplicateView.pairedAlbumsNote.contains("stops adding to it at the next preview that reads it as shared"))
        XCTAssertTrue(ReplicateView.pairedAlbumsNote.contains("What was added before you shared it is shared"))
        // The record is what is read; the owner's own knowledge is still asked for.
        XCTAssertTrue(ReplicateView.titleSheetIntro.contains("an album it marks as shared is never filled"))
        XCTAssertTrue(ReplicateView.titleSheetIntro.contains("If you know one of these is shared, do not confirm"))
        XCTAssertFalse(ReplicateView.titleSheetIntro.contains("cannot tell"))
    }

    func testTheStorageLineSaysWhatIsNotKnownInsteadOfReassuring() {
        var charge = ReplicateCharge()
        charge.copies = 3; charge.found = 3; charge.complete = true
        func texts(_ charge: ReplicateCharge?, reported: Bool = true) -> [String] {
            ReplicateView.storageLines(charge, everyCopyReported: reported).map(\.text)
        }
        XCTAssertEqual(texts(charge), [ReplicateView.nothingCharged])
        XCTAssertEqual(texts(nil), [ReplicateView.chargeUnread])
        XCTAssertEqual(texts(charge, reported: false), [ReplicateView.chargeUnreported])
        charge.complete = false
        XCTAssertEqual(texts(charge), [ReplicateView.chargeReadIncomplete])
        charge.complete = true; charge.found = 2
        XCTAssertEqual(texts(charge), ["1 of 3 copies were not found again, so its charge is not known."])
        charge.found = 3; charge.unreadable = 2
        XCTAssertEqual(texts(charge), ["The charge of 2 of 3 copies could not be read, so it is not known."])
        charge.unreadable = 0; charge.items = 1; charge.bytes = 4096
        XCTAssertEqual(ReplicateView.storageLines(charge, everyCopyReported: true).map(\.kind), [.charged])
    }

    func testOnlyAFreshReadGivesAResultAVerdict() {
        var result = ReplicateTargetResult()
        XCTAssertEqual(ReplicateView.resultHeading(result, phase: .applying), "Not checked yet")
        XCTAssertEqual(ReplicateView.storageLines(result, phase: .applying).map(\.text), [ReplicateView.chargeNotCheckedYet])
        // Copied whole, then the run stopped while another account was being checked.
        XCTAssertEqual(ReplicateView.resultHeading(result, phase: .failed(.stopped)), "Not checked")
        XCTAssertEqual(ReplicateView.resultRows(result).first?.value, "0", "a 0 the bridge reported is a count")
        result.left = ReplicatePlanSummary()
        XCTAssertEqual(ReplicateView.resultHeading(result, phase: .finished), "In line")
        XCTAssertTrue(ReplicateView.lowerBoundNote(result, phase: .finished).contains("The check below"))

        var leftOut = ReplicateTargetResult()
        leftOut.leftOutDuringRun = true
        XCTAssertEqual(ReplicateView.resultHeading(leftOut, phase: .finished), "Left out")
        XCTAssertEqual(ReplicateView.storageLines(leftOut, phase: .finished), [], "nothing was sent to it")
    }

    /// A clean read-back is not enough when a try ended early.
    func testAnEarlyEndedTryIsNeverCalledFreeOnTheCard() {
        var charge = ReplicateCharge()
        charge.copies = 1; charge.found = 1; charge.complete = true
        var result = ReplicateTargetResult(left: ReplicatePlanSummary(), charge: charge)
        XCTAssertEqual(ReplicateView.storageLines(result, phase: .finished).map(\.text), [ReplicateView.nothingCharged])
        result.countsAreLowerBound = true
        XCTAssertEqual(ReplicateView.storageLines(result, phase: .finished).map(\.text), [ReplicateView.chargeUnreported])
    }

    func testRemovalsSentBeforeAConfirmationLapsedKeepTheirRow() {
        var result = ReplicateTargetResult()
        result.countsAreLowerBound = true
        XCTAssertFalse(ReplicateView.resultRows(result).contains { $0.label == "Moved to the trash" })
        result.confirmationLapsed = true
        XCTAssertEqual(ReplicateView.resultRows(result).last, ReplicateView.ResultRow(label: "Moved to the trash", value: "not known"))
    }

    /// An account left out during the run is not read again, however long the run goes on.
    func testALeftOutAccountIsNeverPromisedACheck() {
        var result = ReplicateTargetResult()
        result.leftOutDuringRun = true
        result.countsAreLowerBound = true
        XCTAssertEqual(ReplicateView.storageLines(result, phase: .applying).map(\.text), [ReplicateView.chargeNotChecked])
        XCTAssertTrue(ReplicateView.lowerBoundNote(result, phase: .applying).contains("was not read again"))
        // Copies were sent to it, so their charge is still asked about.
        result.countsAreLowerBound = false
        result.totals.copied = 3
        XCTAssertEqual(ReplicateView.storageLines(result, phase: .finished).map(\.text), [ReplicateView.chargeNotChecked])
    }

    func testAnUnreadableAccountAndUnreadableRowsAreSaidPlainly() {
        XCTAssertEqual(ReplicateView.unreadableLine(5), "5 could not be read and are left alone")
        XCTAssertEqual(ReplicateView.unreadableLine(1), "1 could not be read and is left alone")
        // An unreadable count in a read draws its line: more ink than the same page without it.
        let accounts = [reference, target]
        var read = SnapshotReport()
        read.items = 100; read.complete = true
        let plain = controller(accounts)
        plain.applyFixture(stage: .planned, plans: [target.id: plan(trash: 0)], reads: [reference.id: read, target.id: read])
        read.unreadable = 6
        let some = controller(accounts)
        some.applyFixture(stage: .planned, plans: [target.id: plan(trash: 0)], reads: [reference.id: read, target.id: read])
        let page = CGSize(width: 760, height: 1_400)
        XCTAssertGreaterThan(ink(ReplicateView(replicate: some), size: page), ink(ReplicateView(replicate: plain), size: page))
    }

    func testTheSharedAlbumWordsSayWhat() {
        XCTAssertEqual(ReplicateView.heldSharedLine(2), "2 albums are left alone on this account because they are shared or hold other people's photos.")
        XCTAssertTrue(ReplicateView.heldSharedLine(1).contains("1 album is left alone"))
        XCTAssertEqual(ReplicateView.sharedAlbumsLine(3), "3 shared albums; they are replicated as private albums")
        XCTAssertTrue(ReplicateView.titleFillsUnconfirmed.contains("nothing is added to them in this run"))
        XCTAssertTrue(ReplicateView.titleFillsUnconfirmed.contains("offered again"))
        XCTAssertTrue(ReplicateView.sharedAlbumsSentence.contains("shared"))
        XCTAssertTrue(ReplicateView.titleFillsUnconfirmedResult(2).contains("2 albums matched by title were not filled"))
        XCTAssertTrue(ReplicateView.flagsFailedResult(3).contains("3 archive or favourite changes"))
    }

    func testAPlanWithTitleMatchedAndHeldAlbumsDrawsMoreAndTheSheetFits() {
        let accounts = [reference, target]
        let plain = controller(accounts)
        plain.applyFixture(stage: .planned, plans: [target.id: plan(trash: 0)])
        let listed = controller(accounts)
        listed.applyFixture(stage: .planned, plans: [target.id: planWithAlbums()])
        let page = CGSize(width: 760, height: 1_400)
        XCTAssertGreaterThan(ink(ReplicateView(replicate: listed), size: page), ink(ReplicateView(replicate: plain), size: page))
        let sheet = TitleFillSheet(accountTitle: "jane@example.com", plan: planWithAlbums(), onConfirm: {}, onCancel: {})
        let fit = size(sheet, width: 560)
        XCTAssertLessThan(fit.height, 900)
        XCTAssertGreaterThan(ink(sheet, size: CGSize(width: 560, height: 560)), 0.02)
    }
}
