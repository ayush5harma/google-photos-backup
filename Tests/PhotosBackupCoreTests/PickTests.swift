import Foundation
@testable import PhotosBackupCore
import Testing

/// Choose Photos: which accounts a hand-picked selection goes to.
@Suite struct PickTargetTests {
    private func targets(_ ids: [String], restricted: Set<String> = [], primary: String? = "first", others: [String] = ["second"],
                         records: [String: BackupState] = [:]) -> [PickTarget] {
        BackupPlanner.pickTargets(ids, restricted: restricted, primary: primary, others: others) { records[$0] }
    }

    @Test func thePrimaryAndEveryOtherAccountABackupGoesToTakeThePicks() {
        #expect(targets(["a", "b"]) == [.init(account: "first", assetIDs: ["a", "b"]), .init(account: "second", assetIDs: ["a", "b"])])
    }

    /// A hidden photo never goes to any account but the primary, nor does one
    /// PhotoKit would not show, which may be hidden.
    @Test func restrictedPicksGoToThePrimaryAlone() {
        #expect(targets(["a", "hidden"], restricted: ["hidden"])
            == [.init(account: "first", assetIDs: ["a", "hidden"]), .init(account: "second", assetIDs: ["a"])])
        #expect(targets(["hidden"], restricted: ["hidden"]) == [.init(account: "first", assetIDs: ["hidden"])])
    }

    @Test func thePrimaryIsNotListedTwice() {
        #expect(targets(["a"], others: ["first", "second"]).map(\.account) == ["first", "second"])
    }

    @Test func withoutAPrimaryThatCanRunARestrictedPickGoesNowhere() {
        #expect(targets(["a", "hidden"], restricted: ["hidden"], primary: nil) == [.init(account: "second", assetIDs: ["a"])])
        #expect(targets(["a"], primary: nil, others: []).isEmpty)
    }

    /// Each account takes only what its own record lacks; a repeat in the
    /// selection counts once.
    @Test func whatAnAccountAlreadyHasIsLeftOut() {
        var first = BackupState()
        first.recordUpload(assetID: "a", mediaKey: "first-a", existing: false)
        #expect(targets(["a", "b", "b"], records: ["first": first])
            == [.init(account: "first", assetIDs: ["b"]), .init(account: "second", assetIDs: ["a", "b"])])
        #expect(targets(["a"], others: [], records: ["first": first]).isEmpty)
    }
}

/// The picks waiting to be uploaded, and when one more run is worth starting.
@Suite struct PickQueueTests {
    @Test func picksWaitPerAccountOnceEach() {
        var queue = PickQueue()
        queue.add(["a", "b"], for: "first")
        queue.add(["b", "c"], for: "first")
        queue.add(["a"], for: "second")
        #expect(queue.ids(for: "first") == ["a", "b", "c"])
        #expect(queue.ids(for: "second") == ["a"])
        #expect(queue.accounts == ["first", "second"])
        #expect(queue.contains("c", for: "first"))
        #expect(!queue.contains("c", for: "second"))
        #expect(queue.isWaiting("c"))
    }

    @Test func whatIsDoneLeavesTheQueue() {
        var queue = PickQueue()
        queue.add(["a", "b"], for: "first")
        queue.drop(for: "first") { $0 == "a" }
        #expect(queue.ids(for: "first") == ["b"])
        queue.drop(for: "first") { _ in true }
        #expect(queue.isEmpty)
        #expect(queue.accounts.isEmpty)
        #expect(!queue.isWaiting("b"))
    }

    /// A pass takes what it has not failed or confirmed already.
    @Test func aPassPlansWhatIsStillToDo() {
        var queue = PickQueue()
        queue.add(["a", "b"], for: "first")
        #expect(queue.plan(for: "first", excluding: ["a"]) == ["b"])
        #expect(queue.plan(for: "second", excluding: []).isEmpty)
        #expect(queue.ids(for: "first") == ["a", "b"], "planning removes nothing")
    }

    /// What a run planned and did not send (a halted account) waits for the
    /// next run someone starts; it must never start one by itself, again and
    /// again.
    @Test func whatTheRunPlannedNeverStartsAnother() {
        var queue = PickQueue()
        queue.add(["a"], for: "first")
        queue.runStarted()
        _ = queue.plan(for: "first", excluding: [])
        #expect(!queue.hasUnplanned(among: ["first"]))
    }

    @Test func picksTheRunNeverPlannedStartOneMore() {
        var queue = PickQueue()
        queue.add(["a"], for: "first")
        queue.runStarted()
        _ = queue.plan(for: "first", excluding: [])
        queue.add(["b"], for: "first")
        #expect(queue.hasUnplanned(among: ["first"]), "picked while the last pass was finishing")
    }

    @Test func picksForAnAccountTheRunDidNotGoToStartOneMore() {
        var queue = PickQueue()
        queue.add(["a"], for: "first")
        queue.add(["a"], for: "second")
        queue.runStarted()
        _ = queue.plan(for: "second", excluding: [])
        #expect(queue.hasUnplanned(among: ["first", "second"]))
        #expect(!queue.hasUnplanned(among: ["second"]), "an account that cannot run starts nothing")
    }

    /// Choosing a failed photo again is a new request for it.
    @Test func choosingAPlannedPhotoAgainCountsAsNew() {
        var queue = PickQueue()
        queue.add(["a"], for: "first")
        queue.runStarted()
        _ = queue.plan(for: "first", excluding: [])
        queue.add(["a"], for: "first")
        #expect(queue.ids(for: "first") == ["a"])
        #expect(queue.hasUnplanned(among: ["first"]))
    }

    @Test func aNewRunHasPlannedNothing() {
        var queue = PickQueue()
        queue.add(["a"], for: "first")
        _ = queue.plan(for: "first", excluding: [])
        queue.runStarted()
        #expect(queue.hasUnplanned(among: ["first"]))
    }

    @Test func removedAccountsAndStopLeaveNothing() {
        var queue = PickQueue()
        queue.add(["a"], for: "first")
        queue.add(["a"], for: "gone")
        queue.keep(accounts: ["first"])
        #expect(queue.accounts == ["first"])
        queue.removeAll()
        #expect(queue.isEmpty)
    }
}
