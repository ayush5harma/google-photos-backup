import Foundation
import Testing
@testable import PhotosBackupCore

/// Two sends to one account that overlap (the iOS engine starts the next
/// batch's uploads while the one before is still being committed): the
/// uploads of one account never exceed its level, and a send that had to
/// queue asks again whether it may go. Order of events only, no timing.
@Suite(.timeLimit(.minutes(1))) struct UploadOverlapTests {
    private func lane(_ fake: FakeUploader, parallel: Int) -> UploadLane {
        UploadLane(account: "a", client: fake, quality: .original,
                   parallelism: UploadParallelism(cap: parallel, automatic: false))
    }

    private func until(_ condition: @Sendable () async -> Bool) async {
        for _ in 0..<1000 where await !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func theNextSendUploadsWhileTheOneBeforeIsStillCommitting() async throws {
        let fake = FakeUploader()
        // The first batch's commit does not answer until NEXT.JPG has begun.
        await fake.set { $0.holdCommitsUntilUploadOf = "NEXT.JPG" }
        let first = (0..<20).map { Staged.item("\($0).JPG") }
        let lane = lane(fake, parallel: 4)
        let recorder = LaneRecorder()
        let done = Flag()
        let one = Task { await lane.send(first, wait: recorder.waiter, report: recorder.reporter, uploadsDone: { await done.set() }) }
        await until { await done.value }
        let two = Task { await lane.send([Staged.item("NEXT.JPG")], wait: recorder.waiter, report: recorder.reporter) }
        #expect(await one.value == .finished)
        #expect(await two.value == .finished)
        let events = await fake.events
        let next = try #require(events.firstIndex(of: "upload NEXT.JPG"))
        let committed = try #require(events.firstIndex(of: "committed 20"))
        #expect(next < committed)
    }

    @Test func uploadsDoneIsSaidAfterTheLastUploadAndBeforeTheCommit() async throws {
        let fake = FakeUploader()
        let recorder = LaneRecorder()
        _ = await lane(fake, parallel: 4).send((0..<20).map { Staged.item("\($0).JPG") }, wait: recorder.waiter,
                                               report: recorder.reporter, uploadsDone: { await fake.note("done") })
        let events = await fake.events
        let done = try #require(events.firstIndex(of: "done"))
        #expect(events[..<done].filter { $0.hasPrefix("upload ") }.count == 20)
        #expect(try #require(events.firstIndex(of: "committed 20")) > done)
    }

    @Test func bytesAnEarlierSendHasNotCommittedYetAreNotSentAgain() async throws {
        let fake = FakeUploader()
        await fake.set { $0.gatedCommits = true }
        let lane = lane(fake, parallel: 2)
        let recorder = LaneRecorder()
        let done = Flag()
        let original = Staged.item("SAME.JPG")
        // Another asset, the same bytes.
        let copy = StagedItem(assetID: "copy", file: original.file, fileName: "COPY.JPG", sha1: original.sha1,
                              timestamp: original.timestamp, size: 1)
        let one = Task { await lane.send([original], wait: recorder.waiter, report: recorder.reporter, uploadsDone: { await done.set() }) }
        await until { await done.value }
        let two = Task { await lane.send([copy], wait: recorder.waiter, report: recorder.reporter) }
        await until { await lane.sendsAwaitingCommit == 1 }
        #expect(await lane.sendsAwaitingCommit == 1)
        await fake.set { $0.gatedCommits = false }
        #expect(await [one.value, two.value] == [.finished, .finished])
        let events = await fake.events
        let committed = try #require(events.firstIndex(of: "committed 1"))
        if let second = events.firstIndex(of: "upload COPY.JPG") { #expect(second > committed) }
        #expect(await recorder.outcomes["copy"] == .committed(mediaKey: "key-SAME.JPG", existing: true))
    }

    @Test func aRefusalInARoundHoldsTheAccountBeforeTheNextSendBegins() async {
        let fake = FakeUploader()
        await fake.set {
            $0.gatedCommits = true
            $0.uploadFailures["A2.JPG"] = [.rateLimited]
        }
        let lane = lane(fake, parallel: 2)
        let first = LaneRecorder(), second = LaneRecorder()
        let done = Flag()
        let one = Task {
            await lane.send([Staged.item("A1.JPG"), Staged.item("A2.JPG")], wait: first.waiter, report: first.reporter,
                            uploadsDone: { await done.set() })
        }
        await until { await done.value }
        let two = Task { await lane.send([Staged.item("B1.JPG")], wait: second.waiter, report: second.reporter) }
        await until { await !second.waits.isEmpty }
        #expect(await second.waits.first != .some(nil))
        await fake.set { $0.gatedCommits = false }
        _ = await [one.value, two.value]
    }

    @Test func aRoundThatEndsTheAccountsPartDoesNotCallTheNextSendIn() async {
        let fake = FakeUploader()
        await fake.set { $0.uploadFailures["BAD.JPG"] = [.auth("Signed out.")] }
        let recorder = LaneRecorder()
        let done = Flag()
        let end = await lane(fake, parallel: 2).send([Staged.item("BAD.JPG"), Staged.item("OK.JPG")], wait: recorder.waiter,
                                                     report: recorder.reporter, uploadsDone: { await done.set() })
        #expect(end == .halted(LaneHalt(kind: .auth, message: "Signed out.")))
        #expect(await !done.value)
    }

    @Test func anAlbumRefusalIsNotClearedByABatchThatWasAlreadyGoing() async {
        let fake = FakeUploader()
        await fake.set { $0.gatedCommits = true }
        let lane = lane(fake, parallel: 2)
        let recorder = LaneRecorder()
        let done = Flag()
        let going = Task {
            await lane.send([Staged.item("B1.JPG")], wait: recorder.waiter, report: recorder.reporter,
                            uploadsDone: { await done.set() })
        }
        await until { await done.value }
        _ = await lane.hitRateLimit()
        await fake.set { $0.gatedCommits = false }
        _ = await going.value
        #expect(await lane.hold(at: Date()) != nil)
    }

    @Test func overlappingSendsNeverUploadMoreAtOnceThanTheAccountsLevel() async {
        let fake = FakeUploader()
        await fake.set { $0.uploadPause = .milliseconds(5) }
        let lane = lane(fake, parallel: 3)
        let recorder = LaneRecorder()
        async let one = lane.send((0..<8).map { Staged.item("a\($0)") }, wait: recorder.waiter, report: recorder.reporter)
        async let two = lane.send((0..<8).map { Staged.item("b\($0)") }, wait: recorder.waiter, report: recorder.reporter)
        #expect(await [one, two] == [.finished, .finished])
        #expect(await fake.mostUploadsAtOnce == 3)
        #expect(await recorder.outcomes.count == 16)
    }

    @Test func aSendThatQueuedAsksAgainAndSendsNothingIfTheRunStopped() async {
        let fake = FakeUploader()
        await fake.set { $0.gated = ["SLOW.MOV"] }
        let lane = lane(fake, parallel: 1)
        let recorder = LaneRecorder()
        let one = Task { await lane.send([Staged.item("SLOW.MOV")], wait: recorder.waiter, report: recorder.reporter) }
        await until { await fake.uploadsStarted == 1 }
        // Clear when first asked, paused by the time the first send is done.
        let asked = Flag()
        let queued = Staged.item("QUEUED.JPG")
        let two = Task {
            await lane.send([queued], wait: { _ in
                let first = await !asked.value
                await asked.set()
                return first
            }, report: recorder.reporter)
        }
        await until { await lane.sendsQueued == 1 }
        #expect(await lane.sendsQueued == 1)
        #expect(await asked.value)
        await fake.set { $0.gated = [] }
        #expect(await one.value == .finished)
        #expect(await two.value == .stopped)
        #expect(await recorder.outcomes[queued.assetID] == .notSent)
        #expect(await !fake.calls.contains("upload QUEUED.JPG"))
    }

    /// Stop can land between any two steps of `send`; wherever it does, the
    /// turn is free for the next one. A race, so tried many times: it can
    /// only fail on a turn really kept.
    @Test func aSendCancelledAtAnyMomentLeavesTheTurnFree() async {
        let lane = lane(FakeUploader(), parallel: 1)
        let recorder = LaneRecorder()
        var kept = false
        for attempt in 0..<20_000 where !kept {
            let send = Task {
                await lane.send([Staged.item("\(attempt).JPG")], wait: { _ in true }, report: recorder.reporter)
            }
            for _ in 0..<(attempt % 8) { await Task.yield() }
            send.cancel()
            _ = await send.value
            kept = await lane.turnTaken
        }
        #expect(!kept)
    }
}

actor Flag {
    private(set) var value = false
    func set() { value = true }
}
