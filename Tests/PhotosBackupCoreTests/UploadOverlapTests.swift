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
        try await Task.sleep(for: .milliseconds(50))
        await fake.set { $0.gatedCommits = false }
        #expect(await [one.value, two.value] == [.finished, .finished])
        let events = await fake.events
        let committed = try #require(events.firstIndex(of: "committed 1"))
        if let second = events.firstIndex(of: "upload COPY.JPG") { #expect(second > committed) }
        #expect(await recorder.outcomes["copy"] == .committed(mediaKey: "key-SAME.JPG", existing: true))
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
        await until { await asked.value }
        try? await Task.sleep(for: .milliseconds(20))
        await fake.set { $0.gated = [] }
        #expect(await one.value == .finished)
        #expect(await two.value == .stopped)
        #expect(await recorder.outcomes[queued.assetID] == .notSent)
        #expect(await !fake.calls.contains("upload QUEUED.JPG"))
    }
}

actor Flag {
    private(set) var value = false
    func set() { value = true }
}
