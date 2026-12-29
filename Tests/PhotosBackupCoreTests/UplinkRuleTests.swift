import Foundation
import Testing
@testable import PhotosBackupCore

/// Uploads at once for the network the phone is on, and what a change of
/// network does to a controller part-way through a run.
@Suite struct UplinkRuleTests {
    private func path(_ interface: NetworkInterface, expensive: Bool = false, constrained: Bool = false) -> NetworkConditions {
        NetworkConditions(online: true, expensive: expensive, constrained: constrained, interface: interface)
    }

    @Test func unmeteredWiFiAllowsSixteen() {
        #expect(UplinkRule.uploadCap(for: path(.wifi)) == 16)
    }

    @Test func mobileDataAndAHotspotAllowFour() {
        #expect(UplinkRule.uploadCap(for: path(.cellular, expensive: true)) == 4)
        #expect(UplinkRule.uploadCap(for: path(.wifi, expensive: true)) == 4)
        #expect(UplinkRule.uploadCap(for: path(.cellular, expensive: true, constrained: true)) == 4)
    }

    @Test func lowDataModeOtherPathsAndAnUnreportedNetworkStayAtEight() {
        #expect(UplinkRule.uploadCap(for: path(.wifi, constrained: true)) == 8)
        #expect(UplinkRule.uploadCap(for: path(.ethernet)) == 8)
        #expect(UplinkRule.uploadCap(for: path(.other)) == 8)
        #expect(UplinkRule.uploadCap(for: nil) == 8)
    }

    @Test func noUploadQueuesForAConnection() {
        #expect(UplinkRule.connectionsPerHost > UplinkRule.uploadCap(for: path(.wifi)))
        #expect(GooglePhotosClient.defaultSession().configuration.httpMaximumConnectionsPerHost == UplinkRule.connectionsPerHost)
    }

    @Test func aChangeOfNetworkMovesTheCapAndStartsFindingAgain() {
        var parallelism = UploadParallelism(cap: 8, automatic: true)
        parallelism.recap(4)
        #expect(parallelism.cap == 4)
        #expect(parallelism.current == 4)
        #expect(!parallelism.mayRise)
        parallelism.recap(16)
        #expect(parallelism.cap == 16)
        #expect(parallelism.current == UploadParallelism.initial)
        #expect(parallelism.isClimbing)
    }

    @Test func theSameCapChangesNothing() {
        var parallelism = UploadParallelism(cap: 16, automatic: true)
        parallelism.measured(UploadSample(bytes: 30_000_000, seconds: 5, items: 20, rateLimited: false, serverFailures: 0))
        let before = parallelism
        parallelism.recap(16)
        #expect(parallelism == before)
    }

    @Test func whatGoogleLoweredStaysLoweredOnAWiderNetwork() {
        var parallelism = UploadParallelism(cap: 8, automatic: true)
        parallelism.measured(UploadSample(bytes: 0, seconds: 1, items: 0, rateLimited: true, serverFailures: 0))
        parallelism.recap(16)
        #expect(parallelism.cap == 16)
        #expect(parallelism.current == 2)
        #expect(!parallelism.mayRise)
    }

    /// Lowered for server trouble and climbing back: the level Google had
    /// trouble at is still not tried after a change of network.
    @Test func aLevelGoogleHadTroubleAtIsRememberedOnANewNetwork() {
        var parallelism = UploadParallelism(cap: 16, automatic: true)
        // Each decision is faster than the one before, so it keeps climbing.
        var bytes: Int64 = 30_000_000
        func faster() {
            bytes *= 2
            parallelism.measured(UploadSample(bytes: bytes, seconds: 5, items: 20, rateLimited: false, serverFailures: 0))
        }
        faster()
        faster()
        let troubled = parallelism.current
        #expect(troubled > UploadParallelism.initial)
        parallelism.measured(UploadSample(bytes: 0, seconds: 1, items: 0, rateLimited: false, serverFailures: 4, requested: 4))
        let lowered = parallelism.current
        for _ in 0..<15 where parallelism.current == lowered { faster() }
        #expect(parallelism.current > lowered && parallelism.current < troubled)
        parallelism.recap(32)
        for _ in 0..<8 { faster() }
        #expect(parallelism.current < troubled)
    }

    @Test func aLaneTakesANewCapForItsNextUploads() async {
        let fake = FakeUploader()
        await fake.set { $0.uploadPause = .milliseconds(5) }
        let lane = UploadLane(account: "a", client: fake, quality: .original,
                              parallelism: UploadParallelism(cap: 8, automatic: true))
        await lane.recap(2)
        let recorder = LaneRecorder()
        _ = await lane.send((0..<6).map { Staged.item("\($0)") }, wait: recorder.waiter, report: recorder.reporter)
        #expect(await fake.mostUploadsAtOnce == 2)
    }
}
