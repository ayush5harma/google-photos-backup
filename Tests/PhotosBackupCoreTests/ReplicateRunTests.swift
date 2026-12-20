import Foundation
import Testing
@testable import PhotosBackupCore

private func account(_ email: String, checked: Bool = true) -> BackupAccount {
    BackupAccount(id: GoogleSignIn.normalizedEmail(email), email: email, stateFile: "state-\(email).json", addedAt: Date(timeIntervalSince1970: 0),
                  storageChecked: checked)
}

@Suite struct ReplicateEligibilityTests {
    let a = account("a@example.com"), b = account("b@example.com"), c = account("c@example.com")

    @Test func oneAccountIsNotEnough() {
        let result = ReplicateEligibility.evaluate(accounts: [a], credentials: [a.id], chosen: nil)
        #expect(result.blocked == .needsTwoAccounts)
        #expect(result.targets.isEmpty)
        #expect(ReplicateEligibility.evaluate(accounts: [], credentials: [], chosen: nil).blocked == .needsTwoAccounts)
    }

    @Test func everyOtherCheckedAccountIsATarget() {
        let result = ReplicateEligibility.evaluate(accounts: [a, b, c], credentials: [a.id, b.id, c.id], chosen: a.id)
        #expect(result.reference == a)
        #expect(result.targets == [b, c])
        #expect(result.excluded.isEmpty)
        #expect(result.blocked == nil)
    }

    @Test func theChosenReferenceIsNeverItsOwnTarget() {
        let result = ReplicateEligibility.evaluate(accounts: [a, b, c], credentials: [a.id, b.id, c.id], chosen: c.id)
        #expect(result.reference == c)
        #expect(result.targets == [a, b])
    }

    @Test func aChoiceThatIsNoLongerSignedInFallsBackToTheFirstAccount() {
        let result = ReplicateEligibility.evaluate(accounts: [a, b], credentials: [a.id, b.id], chosen: "gone@example.com")
        #expect(result.reference == a)
        #expect(result.targets == [b])
    }

    @Test func anAccountThatHasNotPassedItsStorageCheckIsNotATarget() {
        let waiting = account("w@example.com", checked: false)
        let result = ReplicateEligibility.evaluate(accounts: [a, b, waiting], credentials: [a.id, b.id, waiting.id], chosen: a.id)
        #expect(result.targets == [b])
        #expect(result.excluded == [.init(account: waiting, reason: .storageNotChecked)])
        #expect(result.blocked == nil)
    }

    @Test func anAccountWithoutASignInIsNotATarget() {
        let result = ReplicateEligibility.evaluate(accounts: [a, b, c], credentials: [a.id, c.id], chosen: a.id)
        #expect(result.targets == [c])
        #expect(result.excluded == [.init(account: b, reason: .noSignIn)])
    }

    @Test func noTargetBlocksThePreview() {
        let waiting = account("w@example.com", checked: false)
        let result = ReplicateEligibility.evaluate(accounts: [a, waiting], credentials: [a.id, waiting.id], chosen: a.id)
        #expect(result.blocked == .noTarget)
        #expect(!ReplicateEligibility.Reason.storageNotChecked.text.isEmpty)
    }

    @Test func anAccountLeftOutOfBackupsIsNotATargetWhileBackupsGoToChosenAccounts() {
        var left = account("left@example.com")
        left.chosen = false
        var ticked = account("ticked@example.com")
        ticked.chosen = true
        let result = ReplicateEligibility.evaluate(accounts: [a, ticked, left], credentials: [a.id, ticked.id, left.id], chosen: a.id,
                                                   backupChoice: .chosen)
        #expect(result.targets == [ticked])
        #expect(result.excluded == [.init(account: left, reason: .leftOutOfBackups)])
        #expect(ReplicateEligibility.Reason.leftOutOfBackups.text.contains("left out of backups"))
        // With "All accounts" every account is in, ticked or not.
        let all = ReplicateEligibility.evaluate(accounts: [a, ticked, left], credentials: [a.id, ticked.id, left.id], chosen: a.id, backupChoice: .all)
        #expect(all.targets == [ticked, left])
    }

    @Test func everyEligibleTargetHasASwitchOnByDefaultAndOnlySwitchedOnOnesAreTouched() {
        let result = ReplicateEligibility.evaluate(accounts: [a, b, c], credentials: [a.id, b.id, c.id], chosen: a.id, switchedOff: [b.id])
        #expect(result.eligible == [b, c], "the switch is shown for both")
        #expect(result.targets == [c])
        #expect(result.blocked == nil)
        // A switch belongs to an account, not to the reference: the same account is a target again once another is chosen.
        let swapped = ReplicateEligibility.evaluate(accounts: [a, b, c], credentials: [a.id, b.id, c.id], chosen: c.id, switchedOff: [b.id])
        #expect(swapped.targets == [a])
    }

    @Test func withEveryTargetSwitchedOffThePreviewIsBlockedWithAReason() {
        let result = ReplicateEligibility.evaluate(accounts: [a, b, c], credentials: [a.id, b.id, c.id], chosen: a.id, switchedOff: [b.id, c.id])
        #expect(result.targets.isEmpty)
        #expect(result.blocked == .allSwitchedOff)
        #expect(ReplicateEligibility.Blocked.allSwitchedOff.text.contains("Replicate to this account"))
    }

    @Test func aReferenceWithoutASignInBlocksThePreview() {
        let result = ReplicateEligibility.evaluate(accounts: [a, b], credentials: [b.id], chosen: a.id)
        #expect(result.blocked == .referenceSignedOut)
    }
}

@Suite struct ReplicateRunStateTests {
    private func planned(_ removals: [String: Int] = [:]) -> ReplicateRunState {
        var state = ReplicateRunState()
        state.beginReading()
        state.planned(removals: removals)
        return state
    }

    @Test func aRunWalksIdleReadingPlannedApplyingVerifyingFinished() {
        var state = ReplicateRunState()
        #expect(state.phase == .idle && !state.isRunning)
        do { let ok = state.beginReading(); #expect(ok) }
        #expect(state.phase == .reading && state.isRunning)
        state.planned(removals: [:])
        #expect(state.phase == .planned && !state.isRunning)
        do { let ok = state.beginApplying(); #expect(ok) }
        #expect(state.phase == .applying && state.isRunning)
        state.beginVerifying()
        #expect(state.phase == .verifying && state.isRunning)
        state.finish()
        #expect(state.phase == .finished && !state.isRunning)
    }

    @Test func nothingAppliesWithoutAPreviewedPlan() {
        var state = ReplicateRunState()
        do { let ok = state.beginApplying(); #expect(!ok) }
        state.beginReading()
        do { let ok = state.beginApplying(); #expect(!ok) }
        #expect(state.phase == .reading)
    }

    @Test func aRunningRunCannotBeStartedAgain() {
        var state = planned()
        state.beginApplying()
        do { let ok = state.beginReading(); #expect(!ok) }
        #expect(!state.canPreview)
        do { let ok = state.beginApplying(); #expect(!ok) }
    }

    @Test func removalsAreConfirmedOnlyForTheTargetsTheOwnerConfirmed() {
        var state = planned(["b": 12, "c": 3, "d": 0])
        #expect(!state.confirmsRemovals(for: "b"))
        do { let ok = state.confirmRemovals(target: "b"); #expect(ok) }
        #expect(state.confirmsRemovals(for: "b"))
        #expect(!state.confirmsRemovals(for: "c"))
        // A target whose plan has no removals has nothing to confirm.
        do { let ok = state.confirmRemovals(target: "d"); #expect(!ok) }
        do { let ok = state.confirmRemovals(target: "unknown"); #expect(!ok) }
        #expect(!state.confirmsRemovals(for: "d"))
        state.beginApplying()
        #expect(state.confirmsRemovals(for: "b"))
        #expect(!state.confirmsRemovals(for: "c"))
    }

    @Test func aConfirmationCanBeWithdrawnBeforeTheRun() {
        var state = planned(["b": 2])
        state.confirmRemovals(target: "b")
        state.withdrawConfirmation(target: "b")
        #expect(!state.confirmsRemovals(for: "b"))
    }

    @Test func aConfirmationDoesNotSurviveANewPreview() {
        var state = planned(["b": 2])
        state.confirmRemovals(target: "b")
        state.fail(.stopped)
        do { let ok = state.beginReading(); #expect(ok) }
        #expect(state.confirmed.isEmpty)
        state.planned(removals: ["b": 2])
        #expect(!state.confirmsRemovals(for: "b"))
    }

    @Test func aConfirmationIsNotTakenOutsideThePlannedScreen() {
        var state = ReplicateRunState()
        do { let ok = state.confirmRemovals(target: "b"); #expect(!ok) }
        state.beginReading()
        do { let ok = state.confirmRemovals(target: "b"); #expect(!ok) }
    }

    @Test func aStoppedOrFailedRunCanBeStartedAgain() {
        var state = planned()
        state.beginApplying()
        state.fail(.stopped)
        #expect(state.phase == .failed(.stopped) && state.canPreview)
        do { let ok = state.beginReading(); #expect(ok) }
        state.fail(.message("Google could not be reached"))
        #expect(state.phase == .failed(.message("Google could not be reached")))
        do { let ok = state.beginReading(); #expect(ok) }
    }

    @Test func aFinishedRunCanBeStartedAgain() {
        var state = planned()
        state.beginApplying()
        state.beginVerifying()
        state.finish()
        do { let ok = state.beginReading(); #expect(ok) }
    }

    @Test func resetForgetsThePlanAndItsConfirmationsButNeverDuringARun() {
        var state = planned(["b": 2])
        state.confirmRemovals(target: "b")
        state.reset()
        #expect(state.phase == .idle && state.confirmed.isEmpty && state.plannedRemovals.isEmpty)
        state = planned(["b": 2])
        state.beginApplying()
        state.reset()
        #expect(state.phase == .applying)
    }

    @Test func aFailureOutsideARunChangesNothing() {
        var state = ReplicateRunState()
        state.fail(.stopped)
        #expect(state.phase == .idle)
    }
}

@Suite struct ReplicateTitleFillConfirmationTests {
    private func planned(_ fills: [String: Set<String>] = [:]) -> ReplicateRunState {
        var state = ReplicateRunState()
        state.beginReading()
        state.planned(removals: [:], titleFills: fills)
        return state
    }

    @Test func nothingIsConfirmedUntilTheOwnerConfirmsThatTarget() {
        var state = planned(["b": ["t1", "t2"], "c": ["t3"]])
        #expect(!state.confirmsTitleFills(for: "b"))
        do { let ok = state.confirmTitleFills(target: "b"); #expect(ok) }
        #expect(state.confirmsTitleFills(for: "b"))
        #expect(!state.confirmsTitleFills(for: "c"))
        state.withdrawTitleFills(target: "b")
        #expect(!state.confirmsTitleFills(for: "b"))
    }

    @Test func aTargetWithoutTitleMatchedAlbumsHasNothingToConfirm() {
        var state = planned(["b": ["t1"]])
        do { let ok = state.confirmTitleFills(target: "d"); #expect(!ok) }
        #expect(!state.confirmsTitleFills(for: "d"))
        var empty = planned(["b": []])
        do { let ok = empty.confirmTitleFills(target: "b"); #expect(!ok) }
    }

    @Test func aNewPreviewAndAResetClearTheConfirmation() {
        var state = planned(["b": ["t1"]])
        state.confirmTitleFills(target: "b")
        state.fail(.stopped)
        do { let ok = state.beginReading(); #expect(ok) }
        #expect(state.confirmedTitleFills.isEmpty && state.plannedTitleFills.isEmpty)
        state.planned(removals: [:], titleFills: ["b": ["t1"]])
        #expect(!state.confirmsTitleFills(for: "b"))
        state.confirmTitleFills(target: "b")
        state.reset()
        #expect(!state.confirmsTitleFills(for: "b") && state.confirmedTitleFills.isEmpty)
    }

    @Test func aConfirmationIsNotTakenOutsideThePlannedScreen() {
        var state = ReplicateRunState()
        do { let ok = state.confirmTitleFills(target: "b"); #expect(!ok) }
        state = planned(["b": ["t1"]])
        state.beginApplying()
        do { let ok = state.confirmTitleFills(target: "b"); #expect(!ok) }
    }

    @Test func aNewSetOfAlbumsIsCoveredOnlyWhenItIsASubsetOfTheConfirmedIds() {
        var state = planned(["b": ["t1", "t2"]])
        state.confirmTitleFills(target: "b")
        #expect(state.titleFillsStillCovered(for: "b", by: ["t1"]))
        #expect(state.titleFillsStillCovered(for: "b", by: ["t1", "t2"]))
        #expect(state.titleFillsStillCovered(for: "b", by: []))
        #expect(!state.titleFillsStillCovered(for: "b", by: [], listed: false), "an unreadable list is unknown, not empty")
        // An album that was not on the sheet, even one with the same title, is not covered.
        #expect(!state.titleFillsStillCovered(for: "b", by: ["t1", "t9"]))
        // Nothing confirmed covers nothing.
        #expect(!state.titleFillsStillCovered(for: "c", by: ["t1"]))
        #expect(state.titleFillsStillCovered(for: "c", by: []))
    }
}

@Suite struct ReplicateRateMeterTests {
    @Test func rateIsBytesOverTheWindow() throws {
        var meter = ReplicateRateMeter()
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(meter.rates() == nil)
        meter.record(down: 0, up: 0, at: start)
        #expect(meter.rates() == nil)
        meter.record(down: 8_000_000, up: 2_000_000, at: start.addingTimeInterval(2))
        let rates = try #require(meter.rates())
        #expect(rates.down == 4_000_000)
        #expect(rates.up == 1_000_000)
        #expect(meter.description == "4.0 MB/s down, 1.0 MB/s up")
        // The page shows the two directions on lines of their own.
        #expect(meter.downDescription == "4.0 MB/s")
        #expect(meter.upDescription == "1.0 MB/s")
    }

    @Test func oldReadingsLeaveTheWindow() throws {
        var meter = ReplicateRateMeter()
        let start = Date(timeIntervalSince1970: 1_000)
        meter.record(down: 0, up: 0, at: start)
        meter.record(down: 100_000_000, up: 0, at: start.addingTimeInterval(5))
        meter.record(down: 100_000_000, up: 0, at: start.addingTimeInterval(20))
        meter.record(down: 100_000_000, up: 0, at: start.addingTimeInterval(24))
        // The fast first seconds are older than ten seconds now.
        #expect(try #require(meter.rates()).down == 0)
    }
}
