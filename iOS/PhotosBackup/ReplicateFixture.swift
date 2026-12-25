#if DEBUG
import Foundation
import PhotosBackupCore

/// Made-up Replicate states for screenshots (PHOTOS_BACKUP_REPLICATE):
/// SnapshotFixture's three accounts, with the first as the reference and both
/// others past their storage check. File names and albums are invented; no
/// bridge runs and no file is written.
extension SnapshotFixture {
    static func applyReplicate(to model: AppModel, _ scene: AppEnvironment.ReplicateScene) {
        guard scene != .oneaccount else { return model.replicate.applyFixture(stage: .idle) }
        let reference = GoogleSignIn.normalizedEmail(primary)
        let first = GoogleSignIn.normalizedEmail(family)
        let second = GoogleSignIn.normalizedEmail(archive)
        var reads: [String: SnapshotReport] = [:]
        for (id, items, albums) in [(reference, 28_334, 203), (first, 17_902, 118), (second, 3_120, 9)] {
            var report = SnapshotReport()
            report.items = items
            report.albums = albums
            report.complete = !(scene == .incomplete && id == reference)
            if id == reference {
                report.untitled = 3
                report.unhashed = 14
                report.locked = 12
                report.sharedAlbums = 3
                if scene == .incomplete { report.undecoded = 2 }
            }
            reads[id] = report
        }
        let plans = [first: firstPlan(incomplete: scene == .incomplete), second: secondPlan(incomplete: scene == .incomplete)]
        switch scene {
        case .idle, .oneaccount:
            model.replicate.applyFixture(stage: .idle)
        case .planned, .incomplete:
            model.replicate.applyFixture(stage: .planned, plans: plans, reads: reads, confirm: scene == .planned ? [second] : [])
        case .applying, .holding:
            var progress = ReplicateApplyProgress(account: archive, index: 2, count: 2, phase: .copy, done: 8_410, total: 25_214,
                                                  bytesDown: 21_600_000_000, bytesUp: 21_100_000_000, threads: 8)
            progress.rateDown = "8.2 MB/s"
            progress.rateUp = "3.9 MB/s"
            if scene == .holding { progress.hold = ReplicateHold(until: Date().addingTimeInterval(95), retry: 1, of: 3, threads: 4) }
            // The second account is going, so the first is already done.
            model.replicate.applyFixture(stage: .planned, plans: plans,
                                         results: results(first: first, second: second).filter { $0.key == first },
                                         reads: reads, running: progress)
        case .finished:
            model.replicate.applyFixture(stage: .finished, plans: plans, results: results(first: first, second: second),
                                         reads: reads, confirm: [second])
        }
    }

    private static func names(_ count: Int, from first: Int) -> [ReplicateRemovals.TrashEntry] {
        (first..<first + count).map { ReplicateRemovals.TrashEntry(dedup: "fixture-\($0)", name: "IMG_\($0).HEIC") }
    }

    private static func firstPlan(incomplete: Bool) -> ReplicateTargetPlan {
        var summary = ReplicatePlanSummary()
        summary.copy = 1_204
        summary.copyBytes = 3_800_000_000
        summary.albumsCreate = 2
        summary.albumsFill = 4
        summary.albumAdds = 311
        summary.archive = 18
        summary.favourite = 4
        summary.trash = incomplete ? 0 : 12
        summary.albumRemovals = 1
        summary.titleFills = 2
        summary.titleFillAdds = 20
        summary.albumsHeldShared = 1
        summary.albumsHeldUntitled = 1
        var skipped = ReplicatePlanSkipped()
        skipped.targetTrashed = 7
        skipped.unreadable = 4
        let albums = [
            ReplicatePlanAlbum(title: "Iceland, June 2025", creates: true, adds: 212),
            ReplicatePlanAlbum(title: "Winter 2025", creates: true, adds: 41),
            ReplicatePlanAlbum(title: "Family", creates: false, adds: 38, target: "fixture-t1", matched: .ledger),
            ReplicatePlanAlbum(title: "Recipes", creates: false, adds: 6, target: "fixture-t2", matched: .ledger),
            ReplicatePlanAlbum(title: "School photos", creates: false, adds: 14, target: "fixture-t3", matched: .title),
            ReplicatePlanAlbum(title: "Holidays 2019", creates: false, adds: 6, target: "fixture-t4", matched: .title),
            ReplicatePlanAlbum(title: "Grandparents", creates: false, adds: 0, target: "fixture-t5", matched: .ledger,
                               held: .targetShared, wouldAdd: 23),
            ReplicatePlanAlbum(title: "Summer in Jibhi", creates: true, adds: 0, matched: .new, held: .targetUntitled, wouldAdd: 7),
        ]
        var plan = ReplicateTargetPlan(
            summary: summary, skipped: skipped, alarm: false,
            removals: ReplicateRemovals(trash: incomplete ? [] : names(12, from: 4_102),
                                        album: [.init(source: "a1", target: "b1", title: "Iceland, June 2025", dedup: "x", name: "IMG_3310.HEIC")]),
            albums: albums)
        if incomplete { plan.held = ReplicatePlanHeld(removals: .sourceIncomplete) }
        return plan
    }

    private static func secondPlan(incomplete: Bool) -> ReplicateTargetPlan {
        var summary = ReplicatePlanSummary()
        summary.copy = 25_214
        summary.copyBytes = 61_400_000_000
        summary.albumsCreate = incomplete ? 0 : 109
        summary.albumsFill = 9
        summary.albumAdds = 9_820
        summary.archive = 1_204
        summary.favourite = 311
        summary.trash = incomplete ? 0 : 120
        // The planner raises the alarm only over removals it lists.
        var plan = ReplicateTargetPlan(summary: summary, skipped: ReplicatePlanSkipped(), alarm: !incomplete,
                                       removals: ReplicateRemovals(trash: incomplete ? [] : names(120, from: 5_001), alarm: !incomplete))
        if incomplete { plan.held = ReplicatePlanHeld(removals: .sourceIncomplete, albumCreate: .targetIncomplete) }
        return plan
    }

    private static func results(first: String, second: String) -> [String: ReplicateTargetResult] {
        var totals = ReplicateTotals()
        totals.copied = 1_203
        totals.failed = 1
        totals.albumsCreated = 2
        totals.albumsFilled = 2
        totals.albumAdds = 291
        totals.archived = 18
        totals.favourited = 4
        totals.removalsUnconfirmed = 12
        totals.titleFillsUnconfirmed = 2
        totals.albumRemovalsUnsupported = 1
        var left = ReplicatePlanSummary()
        left.copy = 1
        left.trash = 12
        left.albumRemovals = 1
        left.albumsHeldUntitled = 1
        var charge = ReplicateCharge()
        charge.copies = 1_203
        charge.found = 1_203
        charge.complete = true
        // The second account: stopped partway, so nothing about it is claimed as checked.
        var short = ReplicateTotals()
        short.copied = 8_410
        return [
            first: ReplicateTargetResult(totals: totals, left: left, charge: charge,
                                         failures: [ReplicateFailedItem(name: "IMG_4120.MOV", message: "Google could not process this file (400)")]),
            second: ReplicateTargetResult(totals: short, removalsConfirmed: true, countsAreLowerBound: true),
        ]
    }
}
#endif
