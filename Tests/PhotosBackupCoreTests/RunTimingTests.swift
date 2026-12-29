import Foundation
import Testing
@testable import PhotosBackupCore

/// Where a run's time goes: wall seconds per phase, however many pieces of
/// work a phase has going at once, and a log line that holds numbers only.
@Suite struct RunTimingTests {
    private let start = ContinuousClock.now

    private func at(_ seconds: Double) -> ContinuousClock.Instant { start + .seconds(seconds) }

    @Test func overlappingWorkInOnePhaseIsCountedOnce() {
        var timing = RunTiming()
        timing.begin(.upload, at: at(0))
        timing.begin(.upload, at: at(1))
        timing.end(.upload, at: at(3))
        timing.end(.upload, at: at(5))
        #expect(timing.totals(at: at(9)).milliseconds(.upload) == 5_000)
    }

    @Test func phasesAreCountedSideBySide() {
        var timing = RunTiming()
        timing.begin(.export, at: at(0))
        timing.begin(.upload, at: at(1))
        timing.end(.export, at: at(2))
        timing.end(.upload, at: at(4))
        let totals = timing.totals(at: at(4))
        #expect(totals.milliseconds(.export) == 2_000)
        #expect(totals.milliseconds(.upload) == 3_000)
        #expect(totals.milliseconds(.commit) == 0)
    }

    @Test func workStillGoingIsCountedUpToNowAndItsEndAloneIsIgnored() {
        var timing = RunTiming()
        timing.end(.hash, at: at(1))
        timing.begin(.commit, at: at(2))
        #expect(timing.totals(at: at(3.5)).milliseconds(.commit) == 1_500)
        #expect(timing.totals(at: at(3.5)).milliseconds(.hash) == 0)
    }

    @Test func aBatchIsWhatWasAddedSinceTheLastOne() {
        var timing = RunTiming()
        timing.begin(.export, at: at(0))
        timing.end(.export, at: at(2))
        timing.sent(items: 2, bytes: 300)
        let first = timing.totals(at: at(2))
        timing.begin(.export, at: at(5))
        timing.end(.export, at: at(6))
        timing.sent(items: 1, bytes: 50)
        let batch = timing.totals(at: at(6)).since(first)
        #expect(batch.items == 1)
        #expect(batch.bytes == 50)
        #expect(batch.milliseconds(.export) == 1_000)
    }

    @Test func theLineHoldsNamesOfMeasuresAndWholeNumbersOnly() throws {
        var timing = RunTiming()
        timing.begin(.album, at: at(0))
        timing.end(.album, at: at(0.25))
        timing.sent(items: 3, bytes: 4_000_000)
        let line = RunTiming.line(timing.totals(at: at(1)), parallel: 8, accounts: 2,
                                  network: NetworkConditions(expensive: true, constrained: false, interface: .cellular))
        let fields = line.split(separator: " ").map { $0.split(separator: "=") }
        #expect(fields.allSatisfy { $0.count == 2 && Int64($0[1]) != nil })
        #expect(line.hasPrefix("items=3 bytes=4000000 "))
        #expect(line.contains("album_ms=250"))
        #expect(line.contains("parallel=8 accounts=2 wifi=0 mobile=1 constrained=0"))
        for phase in RunTiming.Phase.allCases { #expect(line.contains("\(phase.rawValue)_ms=")) }
    }

    @Test func anUnreportedNetworkIsNeitherWiFiNorMobile() {
        let line = RunTiming.line(RunTiming().totals(at: at(0)), parallel: 4, accounts: 1, network: nil)
        #expect(line.hasSuffix("wifi=0 mobile=0 constrained=0"))
    }

    @Test func theTimerTakesCallsFromAnyThread() async {
        let timer = RunTimer()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    timer.begin(.upload)
                    timer.sent(items: 1, bytes: 1)
                    timer.end(.upload)
                }
            }
        }
        #expect(timer.totals().items == 100)
    }

    @Test func theTimedClientCountsUploadsAndCommitsApart() async throws {
        let fake = FakeUploader()
        let timer = RunTimer()
        let client = TimedUploader(fake, timer: timer)
        _ = try await client.findRemoteMedia(sha1: Data())
        let file = try await client.upload(file: URL(fileURLWithPath: "/tmp/a"), fileName: "a", sha1: Data(),
                                           timestamp: Date(), progress: nil)
        _ = try await client.commit([file], quality: .original)
        _ = try await client.createAlbum(name: "n", mediaKeys: ["k"])
        #expect(await fake.calls == ["find", "upload a", "commit 1", "create 1"])
        // Each phase was opened and closed again: nothing keeps running.
        let now = timer.totals()
        try await Task.sleep(for: .milliseconds(20))
        #expect(timer.totals().seconds == now.seconds)
    }
}
