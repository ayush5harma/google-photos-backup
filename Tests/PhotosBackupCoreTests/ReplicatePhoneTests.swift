import Foundation
import Testing
@testable import PhotosBackupCore

/// What the iOS app relies on from the shared Replicate code: the native
/// client announcing its writes, the phone's limits, and the two things its
/// host is asked and told. Serialized: AccountWrites is one app-wide notice.
@Suite(.serialized) @MainActor final class ReplicatePhoneTests {
    /// The controller holds its host unowned, as it does the app model.
    private var hosts: [Host] = []

    private static let reference = BackupAccount(id: "ref@example.com", email: "ref@example.com", stateFile: "a", addedAt: .distantPast, storageChecked: true)
    private static let target = BackupAccount(id: "target@example.com", email: "target@example.com", stateFile: "b", addedAt: .distantPast, storageChecked: true)

    private final class Host: ReplicateHost {
        var replicateAccounts = [ReplicatePhoneTests.reference, ReplicatePhoneTests.target]
        var credentials = ["ref@example.com": "AUTH-REF", "target@example.com": "AUTH-TARGET"]
        var replicateCredentialAccounts: Set<String> { Set(credentials.keys) }
        func replicateCredential(for id: String) -> String? { credentials[id] }
        var replicateReferenceChoice: String?
        var replicateBackupChoice: AccountsChoice { .all }
        var replicateTargetsOff: Set<String> = []
        var replicateThreads: Int { 8 }
        var replicateMaxTempBytes: Int64 = 123_000_000
        var replicateBusyWith: String?
        var logged: [String] = []
        func log(_ category: EventCategory, _ message: String, problem: Bool) { logged.append(message) }
        var runningChanges: [Bool] = []
        weak var controller: ReplicateController?
        func replicateRunningChanged() { runningChanges.append(controller?.isRunning ?? false) }
    }

    /// Answers a preview of one target with one photo to copy, and an apply
    /// with nothing, so a run ends without its result.
    private final class Bridge: ReplicateBridge {
        var requests: [BridgeRequest] = []
        var launchError: String?

        struct Missing: LocalizedError {
            let errorDescription: String?
        }

        func run(_ request: BridgeRequest, onEvent: (BridgeEvent) -> Void) async throws -> Int32 {
            if let launchError { throw Missing(errorDescription: launchError) }
            requests.append(request)
            switch request.command {
            case "snapshot":
                var report = SnapshotReport()
                report.complete = true
                onEvent(.snapshot(report))
            case "replicate-plan":
                var summary = ReplicatePlanSummary()
                summary.copy = 1
                let out = try #require(request.out)
                let file = #"{"summary":{"copy":1},"removals":{"trash":[]},"albums":[]}"#
                try Data(file.utf8).write(to: URL(fileURLWithPath: out))
                onEvent(.plan(summary: summary, skipped: ReplicatePlanSkipped(), alarm: false, path: out, held: ReplicatePlanHeld()))
            default:
                break
            }
            return 0
        }

        func terminate() {}
    }

    private func setUp() -> (ReplicateController, Host, Bridge, ReplicateStore) {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("replicate-phone-\(UUID().uuidString)", isDirectory: true)
        let host = Host()
        let bridge = Bridge()
        let store = ReplicateStore(supportDirectory: support)
        let controller = ReplicateController(host: host, store: store, bridge: bridge)
        host.controller = controller
        hosts.append(host)
        return (controller, host, bridge, store)
    }

    private func preview(_ controller: ReplicateController) async {
        controller.preview()
        await controller.waitUntilIdle()
    }

    // MARK: - The native client says when it writes

    private final class Heard {
        var count = 0
        private var token: (any NSObjectProtocol)?

        @MainActor init() {
            token = NotificationCenter.default.addObserver(forName: AccountWrites.starting, object: nil, queue: nil) { [unowned self] _ in
                count += 1
            }
        }

        func stop() { token.map(NotificationCenter.default.removeObserver) }
    }

    @Test func everyWritingCallOfTheNativeClientIsAnnouncedAndTheReadsAreNot() async throws {
        let heard = Heard()
        defer { heard.stop() }
        let fake = FakeUploader()
        let client = AnnouncedUploader(fake)

        _ = try await client.findRemoteMedia(sha1: Data([1]))
        _ = try? await client.hasOriginalDownload(mediaKey: "key")
        #expect(heard.count == 0)

        let file = try await client.upload(file: URL(fileURLWithPath: "/nowhere"), fileName: "a.jpg", sha1: Data([1]), timestamp: .distantPast, progress: nil)
        #expect(heard.count == 1)
        _ = try await client.commit([file], quality: .original)
        #expect(heard.count == 2)
        _ = try await client.commitOne(file, quality: .original)
        #expect(heard.count == 3)
        let album = try await client.createAlbum(name: "Trip", mediaKeys: ["key-a.jpg"])
        #expect(heard.count == 4)
        try await client.addToAlbum(album, mediaKeys: ["key-a.jpg"])
        #expect(heard.count == 5)
        #expect(await fake.calls.filter { !$0.hasPrefix("find") }.count >= 5, "each call still reaches the client")
    }

    @Test func aBackupsFirstUploadDiscardsThePreviewedPlan() async throws {
        let (controller, _, _, store) = setUp()
        await preview(controller)
        #expect(controller.state.phase == .planned)

        let client = AnnouncedUploader(FakeUploader())
        _ = try await client.findRemoteMedia(sha1: Data([1]))
        #expect(controller.state.phase == .planned, "a backup that only reads leaves the plan")
        _ = try await client.upload(file: URL(fileURLWithPath: "/nowhere"), fileName: "a.jpg", sha1: Data([1]), timestamp: .distantPast, progress: nil)

        #expect(controller.state.phase == .idle)
        #expect(controller.plans.isEmpty)
        #expect(controller.notice == "A backup ran since the preview. Preview again.")
        #expect(!store.hasRunFiles)
    }

    // MARK: - What the host is asked and told

    @Test func applyTakesItsTemporarySpaceLimitFromTheHost() async throws {
        let (controller, host, bridge, _) = setUp()
        await preview(controller)
        controller.replicate()
        await controller.waitUntilIdle()
        let apply = try #require(bridge.requests.first { $0.command == "replicate-apply" })
        #expect(apply.maxTempBytes == host.replicateMaxTempBytes)
        #expect(apply.threads == 8)
    }

    @Test func theHostHearsWhenARunStartsAndWhenItEnds() async throws {
        let (controller, host, _, _) = setUp()
        await preview(controller)
        #expect(host.runningChanges == [true, false])
        controller.replicate()
        await controller.waitUntilIdle()
        #expect(host.runningChanges == [true, false, true, false])
    }

    @Test func aMissingEngineIsSaidOnThePageAndClaimsNothing() async throws {
        let (controller, _, bridge, store) = setUp()
        bridge.launchError = "The Replicate engine is not installed in this build."
        await preview(controller)
        #expect(controller.state.phase == .failed(.message("The Replicate engine is not installed in this build.")))
        #expect(controller.notice == "The Replicate engine is not installed in this build.")
        #expect(controller.plans.isEmpty && controller.results.isEmpty)
        #expect(!store.hasRunFiles)
    }

    @Test func noCredentialReachesTheTimeline() async throws {
        let (controller, host, bridge, _) = setUp()
        await preview(controller)
        controller.replicate()
        await controller.waitUntilIdle()
        #expect(bridge.requests.contains { $0.authData == "AUTH-TARGET" && $0.sourceAuthData == "AUTH-REF" })
        for line in host.logged { #expect(!line.contains("AUTH-"), "\(line)") }
    }

    // MARK: - The phone's limits

    @Test func aPhoneGivesTheEngineHalfAGigabyteAtMostAndNeverEatsIntoTheFloor() {
        let mib: Int64 = 1 << 20
        #expect(ReplicatePhoneLimits.tempBytes(free: nil) == 512 * mib)
        #expect(ReplicatePhoneLimits.tempBytes(free: 40_000 * mib) == 512 * mib)
        #expect(ReplicatePhoneLimits.tempBytes(free: ReplicatePhoneLimits.freeSpaceFloor + 200 * mib) == 200 * mib)
        #expect(ReplicatePhoneLimits.tempBytes(free: ReplicatePhoneLimits.freeSpaceFloor - 1) == 64 * mib)
        #expect(ReplicatePhoneLimits.tempBytes(free: 0) == 64 * mib)
    }

    @Test func thePhonesReplicateFolderCanBeKeptOutOfDeviceBackups() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("replicate-excluded-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        func excluded(_ url: URL) throws -> Bool? {
            var fresh = URL(fileURLWithPath: url.path)
            fresh.removeAllCachedResourceValues()
            return try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        let kept = ReplicateStore(supportDirectory: support.appendingPathComponent("mac"))
        try kept.prepare()
        #expect(try excluded(kept.directory) == false)
        let phone = ReplicateStore(supportDirectory: support.appendingPathComponent("phone"), excludedFromBackup: true)
        try phone.prepare()
        #expect(try excluded(phone.directory) == true)
    }
}
