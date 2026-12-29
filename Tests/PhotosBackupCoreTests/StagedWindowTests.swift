import Foundation
import Testing
@testable import PhotosBackupCore

/// What preparation may hold on the phone's disk ahead of the uploads.
@Suite struct StagedWindowTests {
    private let mb: Int64 = 1_000_000
    private var gb: Int64 { 1_000 * mb }

    private func window(_ chunks: (bytes: Int64, started: Bool)..., accounts: Set<String> = ["a"]) -> StagedWindow {
        var window = StagedWindow()
        for (id, chunk) in chunks.enumerated() {
            window.add(id, bytes: chunk.bytes, accounts: accounts)
            if chunk.started { window.started(id) }
        }
        return window
    }

    @Test func twoBatchesAheadAreEnoughUntilOneStartsUploading() {
        var window = window((bytes: mb, started: false), (bytes: mb, started: false))
        #expect(!window.mayPrepare(freeSpace: nil))
        window.started(0)
        #expect(window.mayPrepare(freeSpace: nil))
    }

    @Test func aGigabyteAheadIsEnoughHoweverFewBatches() {
        #expect(!window((bytes: gb, started: false)).mayPrepare(freeSpace: nil))
        #expect(window((bytes: gb - 1, started: false)).mayPrepare(freeSpace: nil))
    }

    @Test func aLargeVideoStillFlowsTheNextIsPreparedWhileItUploads() {
        #expect(window((bytes: 4 * gb, started: true)).mayPrepare(freeSpace: nil))
    }

    @Test func theBatchBeingBuiltClosesAtTheByteLimitCountingWhatIsStillExporting() {
        let empty = StagedWindow()
        #expect(empty.mayExport(building: 600 * mb, inFlight: 300 * mb, next: 50 * mb, freeSpace: nil) == .go)
        #expect(empty.mayExport(building: 600 * mb, inFlight: 300 * mb, next: 200 * mb, freeSpace: nil) == .enough)
        #expect(empty.mayExport(building: gb, inFlight: 0, next: nil, freeSpace: nil) == .enough)
        let ahead = window((bytes: 900 * mb, started: false))
        #expect(ahead.mayExport(building: 100 * mb, inFlight: 0, next: mb, freeSpace: nil) == .enough)
    }

    @Test func theFirstItemIsExportedHoweverLargeAndNoSecondBesideIt() {
        let empty = StagedWindow()
        #expect(empty.mayExport(building: 0, inFlight: 0, next: 4 * gb, freeSpace: nil) == .go)
        #expect(empty.mayExport(building: 0, inFlight: 4 * gb, next: mb, freeSpace: nil) == .enough)
    }

    @Test func belowTheFreeSpaceFloorTheRunStopsOnlyWhenNothingCanMakeRoom() {
        let floor = ReplicatePhoneLimits.freeSpaceFloor
        #expect(StagedWindow().mayExport(building: 0, inFlight: 0, next: nil, freeSpace: floor - 1) == .outOfSpace)
        #expect(StagedWindow().mayPrepare(freeSpace: floor - 1))
        let held = window((bytes: mb, started: true))
        #expect(held.mayExport(building: 0, inFlight: 0, next: nil, freeSpace: floor - 1) == .enough)
        #expect(!held.mayPrepare(freeSpace: floor - 1))
        #expect(StagedWindow().mayExport(building: mb, inFlight: 0, next: nil, freeSpace: floor - 1) == .enough)
    }

    @Test func besideAnotherExportAnItemMustLeaveTheFloorFree() {
        let floor = ReplicatePhoneLimits.freeSpaceFloor
        let empty = StagedWindow()
        #expect(empty.mayExport(building: 0, inFlight: 100 * mb, next: 100 * mb, freeSpace: floor + 200 * mb) == .go)
        #expect(empty.mayExport(building: 0, inFlight: 100 * mb, next: 100 * mb, freeSpace: floor + 199 * mb) == .enough)
        // Alone, it is judged on the floor only, as before 2026-12-29.
        #expect(empty.mayExport(building: 0, inFlight: 0, next: 100 * mb, freeSpace: floor) == .go)
    }

    @Test func aBatchsFilesGoWhenTheLastAccountIsDoneWithThem() {
        var window = window((bytes: mb, started: true), accounts: ["a", "b"])
        let answer1 = window.finished(0, by: "a")
        #expect(!answer1)
        let answer2 = window.finished(0, by: "b")
        #expect(answer2)
        #expect(window.isEmpty)
    }

    @Test func aSlowerAccountIsWaitedForOnlyOnceAGigabyteIsKeptForIt() {
        var window = window((bytes: 600 * mb, started: true), (bytes: 600 * mb, started: true), accounts: ["fast", "slow"])
        let answer3 = window.finished(0, by: "fast")
        #expect(!answer3)
        #expect(window.mayPrepare(freeSpace: nil))
        let answer4 = window.finished(1, by: "fast")
        #expect(!answer4)
        #expect(!window.mayPrepare(freeSpace: nil))
        let answer5 = window.finished(0, by: "slow")
        #expect(answer5)
        #expect(window.mayPrepare(freeSpace: nil))
    }

    @Test func anAccountThatStopsKeepsNothingWaiting() {
        var window = window((bytes: gb, started: true), (bytes: mb, started: false), accounts: ["a", "b"])
        let answer6 = window.finished(0, by: "a")
        #expect(!answer6)
        let answer7 = window.drop("b")
        #expect(answer7 == [0])
        #expect(!window.isEmpty)
        let answer8 = window.drop("a")
        #expect(answer8 == [1])
        #expect(window.isEmpty)
    }

    @Test func stopClearsTheWindowAndNamesEveryBatchToDelete() {
        var window = window((bytes: gb, started: true), (bytes: gb, started: false), accounts: ["a", "b"])
        let answer9 = window.clear()
        #expect(answer9.sorted() == [0, 1])
        #expect(window.isEmpty)
        #expect(window.mayPrepare(freeSpace: nil))
    }

    /// A large video exported beside another with no room would fail; it
    /// waits for the one going up to be deleted instead.
    @Test func anItemThatDoesNotFitTheDiskWaitsWhileSomethingIsStillHeld() {
        var window = StagedWindow()
        window.add(0, bytes: 4_000_000_000, accounts: ["a"])
        window.started(0)
        let free = StagedWindow.freeSpaceFloor + 2_000_000_000
        let held = window.mayExport(building: 0, inFlight: 0, next: 4_000_000_000, freeSpace: free)
        #expect(held == .enough)
        let gone = window.finished(0, by: "a")
        #expect(gone)
        let alone = window.mayExport(building: 0, inFlight: 0, next: 4_000_000_000, freeSpace: free)
        #expect(alone == .go)
    }
}
