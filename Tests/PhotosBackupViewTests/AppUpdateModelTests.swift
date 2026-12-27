import Foundation
import PhotosBackupCore
import Testing
@testable import PhotosBackup

/// The automatic check and the offer, against a canned release list: nothing
/// reaches GitHub, and settings go to a suite of their own.
@MainActor
@Suite struct AppUpdateModelTests {
    private let suite = "gpb-update-model-tests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let server = Server()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
    }

    private func model(current: String = "0.11.1") -> AppUpdateModel {
        var source = AppUpdateModel.Source()
        source.running = current
        let server = server
        source.load = { _ in try server.answer() }
        source.installer.fetch = { asset, _ in
            server.downloaded(asset.url)
            throw AppUpdateFailure.downloadFailed("stopped by the test")
        }
        return AppUpdateModel(source: source, defaults: defaults)
    }

    private func cleanUp() { defaults.removePersistentDomain(forName: suite) }

    @Test func anAutomaticCheckOffersTheNewerReleaseWithItsNotes() async {
        defer { cleanUp() }
        server.releases = ["0.12.0", "0.11.1"]
        let model = model()
        #expect(model.banner == nil)
        await model.checkIfDue(now: now)
        #expect(server.asked == 1)
        #expect(model.banner?.version == "0.12.0")
        #expect(model.banner?.notes.releases.map(\.version) == ["0.12.0"])
        #expect(model.phase == .available(version: "0.12.0", page: Server.page("0.12.0"), canInstall: true))
        #expect(server.downloads.isEmpty, "nothing is downloaded without a click")
    }

    @Test func theNextStartAsksAgainForAnUpdateStillWaiting() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let first = model()
        await first.checkIfDue(now: now)
        // Coming back to the same process keeps the day.
        await first.checkIfDue(now: now.addingTimeInterval(3600))
        #expect(server.asked == 1)

        let restarted = model()
        await restarted.checkIfDue(now: now.addingTimeInterval(3600))
        #expect(server.asked == 2)
        #expect(restarted.banner?.version == "0.12.0")
        await restarted.checkIfDue(now: now.addingTimeInterval(7200))
        #expect(server.asked == 2)

        // Once that version is the one running, a start waits for the day again.
        let updated = model(current: "0.12.0")
        await updated.checkIfDue(now: now.addingTimeInterval(7200))
        #expect(server.asked == 2)
    }

    @Test func aStartWithNothingWaitingDoesNotAskAgain() async {
        defer { cleanUp() }
        server.releases = ["0.11.1"]
        await model().checkIfDue(now: now)
        await model().checkIfDue(now: now.addingTimeInterval(3600))
        #expect(server.asked == 1)
    }

    @Test func aStartAfterAFailedCheckStillWaitsAnHour() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        await model().checkIfDue(now: now)
        server.status = 403
        await model().checkIfDue(now: now.addingTimeInterval(60))
        #expect(server.asked == 2)
        await model().checkIfDue(now: now.addingTimeInterval(660))
        #expect(server.asked == 2)
    }

    @Test func aFailedAutomaticCheckShowsNothingAndWaitsAnHour() async {
        defer { cleanUp() }
        server.status = 403
        let model = model()
        await model.checkIfDue(now: now)
        #expect(model.phase == .idle)
        #expect(model.banner == nil)
        #expect(model.installFailure == nil)
        await model.checkIfDue(now: now.addingTimeInterval(3599))
        #expect(server.asked == 1)
        server.status = 200
        server.releases = ["0.12.0"]
        await model.checkIfDue(now: now.addingTimeInterval(3600))
        #expect(server.asked == 2)
        #expect(model.banner?.version == "0.12.0")
    }

    @Test func withTheSwitchOffOnlyAPersonCausesARequest() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let first = model()
        #expect(first.checksAutomatically)
        first.checksAutomatically = false
        await first.checkIfDue(now: now)
        let reopened = model()
        #expect(!reopened.checksAutomatically)
        await reopened.checkIfDue(now: now)
        #expect(server.asked == 0)
        await reopened.check()
        #expect(server.asked == 1)
        #expect(reopened.banner?.version == "0.12.0")
    }

    @Test func aDevelopmentBuildAsksNothingByItself() async {
        defer { cleanUp() }
        await model(current: "Development build").checkIfDue(now: now)
        #expect(server.asked == 0)
    }

    @Test func laterHidesTheOfferUntilTheAppIsOpenedAgain() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let model = model()
        await model.checkIfDue(now: now)
        model.later()
        #expect(model.banner == nil)
        await model.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        #expect(model.banner == nil, "the same version stays put away")
        let restarted = self.model()
        await restarted.checkIfDue(now: now.addingTimeInterval(26 * 3600))
        #expect(restarted.banner?.version == "0.12.0")
    }

    @Test func aSkippedVersionReturnsOnlyForAPersonOrANewerRelease() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let first = model()
        await first.checkIfDue(now: now)
        first.skip("0.12.0")
        #expect(first.banner == nil)
        #expect(first.phase == .idle)

        // A skipped version is not waiting: a start inside the day asks nothing.
        await model().checkIfDue(now: now.addingTimeInterval(3600))
        #expect(server.asked == 1)

        let reopened = model()
        await reopened.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        #expect(server.asked == 2)
        #expect(reopened.banner == nil)
        #expect(reopened.phase == .idle)
        await reopened.check()
        #expect(reopened.banner?.version == "0.12.0")

        server.releases = ["0.13.0", "0.12.0"]
        let later = model()
        await later.checkIfDue(now: now.addingTimeInterval(50 * 3600))
        #expect(later.banner?.version == "0.13.0")
        #expect(later.banner?.notes.releases.map(\.version) == ["0.13.0", "0.12.0"])
    }

    @Test func skippingFromNotesLeftOpenSkipsTheVersionThatWasRead() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let model = model()
        await model.checkIfDue(now: now)
        // The 0.12.0 sheet stays open while a newer release is found.
        server.releases = ["0.13.0", "0.12.0"]
        await model.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        model.skip("0.12.0")
        #expect(model.banner?.version == "0.13.0")
        #expect(model.phase == .available(version: "0.13.0", page: Server.page("0.13.0"), canInstall: true))
    }

    @Test func anOldInstallErrorDoesNotFollowANewerVersion() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let model = model()
        await model.checkIfDue(now: now)
        await model.install(busy: { true })
        #expect(model.installFailure != nil)
        await model.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        #expect(model.installFailure != nil, "the same version keeps its error")
        server.releases = ["0.13.0"]
        await model.checkIfDue(now: now.addingTimeInterval(50 * 3600))
        #expect(model.installFailure == nil)
        #expect(model.phase == .available(version: "0.13.0", page: Server.page("0.13.0"), canInstall: true))
    }

    @Test func aWithdrawnReleaseIsNoLongerOffered() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let model = model()
        await model.checkIfDue(now: now)
        server.releases = ["0.11.1"]
        await model.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        #expect(model.banner == nil)
        #expect(model.phase == .idle)
        await self.model().checkIfDue(now: now.addingTimeInterval(26 * 3600))
        #expect(server.asked == 2, "nothing is left waiting")
    }

    @Test func theUpdateSettingsAreWrittenBesideOtherStoredStateNotOverIt() async {
        defer { cleanUp() }
        // Settings this copy cannot read must still be there for one that can.
        let unreadable = Data("not settings".utf8)
        defaults.set(unreadable, forKey: "settings")
        server.releases = ["0.12.0"]
        await model().checkIfDue(now: now)
        #expect(defaults.data(forKey: "settings") == unreadable)
        #expect(defaults.data(forKey: "updates") != nil)
    }

    @Test func unreadableUpdateSettingsAskNothingAndAreLeftAlone() async {
        defer { cleanUp() }
        // The switch may have been off; guessing "on" would ignore that.
        let unreadable = Data("not settings".utf8)
        defaults.set(unreadable, forKey: "updates")
        server.releases = ["0.12.0"]
        let model = model()
        #expect(!model.checksAutomatically)
        await model.checkIfDue(now: now)
        #expect(server.asked == 0)
        #expect(defaults.data(forKey: "updates") == unreadable)
        model.checksAutomatically = true
        await model.checkIfDue(now: now)
        #expect(server.asked == 1)
    }

    @Test func aSaveThatFailsShowsNothingAndKeepsWhatWasStored() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        await model().checkIfDue(now: now)
        let stored = defaults.data(forKey: "updates")
        #expect(stored != nil)
        // A time JSON cannot hold makes the write fail.
        let model = model()
        await model.checkIfDue(now: Date(timeIntervalSinceReferenceDate: .infinity))
        #expect(server.asked == 2)
        #expect(defaults.data(forKey: "updates") == stored)
        #expect(model.installFailure == nil)
    }

    @Test func aFailedManualCheckStillSaysSo() async {
        defer { cleanUp() }
        server.status = 403
        let model = model()
        await model.check()
        #expect(model.phase == .failed("Could not check for updates: GitHub answered 403."))
    }

    @Test func theBannersUpdateStillWorksAfterAManualCheckThatFailed() async throws {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let model = model()
        await model.checkIfDue(now: now)
        server.status = 403
        await model.check()
        #expect(model.banner?.version == "0.12.0")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let bundle = folder.appendingPathComponent("Photos Backup.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(await !model.install(busy: { true }, replacing: bundle))
        #expect(server.downloads.isEmpty)
        #expect(model.installFailure == "Wait for the backup to finish, or stop it, then update.")

        #expect(await !model.install(busy: { false }, replacing: bundle))
        #expect(server.downloads.map(\.lastPathComponent) == ["Photos-Backup-0.12.0-macOS-\(AppUpdateFeed.architecture).dmg"])
        #expect(model.installFailure == "The update could not be downloaded: stopped by the test")
        #expect(model.banner?.version == "0.12.0", "the offer stays, to try again")
    }
}

/// What the canned GitHub answers, and what was asked of it.
private final class Server: @unchecked Sendable {
    private let lock = NSLock()
    private var _releases: [String] = []
    private var _status = 200
    private var _asked = 0
    private var _downloads: [URL] = []

    var releases: [String] {
        get { lock.withLock { _releases } }
        set { lock.withLock { _releases = newValue } }
    }
    var status: Int {
        get { lock.withLock { _status } }
        set { lock.withLock { _status = newValue } }
    }
    var asked: Int { lock.withLock { _asked } }
    var downloads: [URL] { lock.withLock { _downloads } }
    func downloaded(_ url: URL) { lock.withLock { _downloads.append(url) } }

    static func page(_ version: String) -> URL {
        URL(string: "https://github.com/ayush5harma/google-photos-backup/releases/tag/v\(version)")!
    }

    func answer() throws -> (Data, Int) {
        let (versions, status) = lock.withLock { () -> ([String], Int) in
            _asked += 1
            return (_releases, _status)
        }
        let list: [[String: Any]] = versions.map { version in
            let name = "Photos-Backup-\(version)-macOS-\(AppUpdateFeed.architecture).dmg"
            return [
                "tag_name": "v\(version)", "html_url": Self.page(version).absoluteString, "body": "- \(version)",
                "published_at": "2026-12-26T08:23:45Z",
                "assets": [[
                    "name": name, "size": 1, "digest": "sha256:\(String(repeating: "ab", count: 32))",
                    "browser_download_url": "https://github.com/ayush5harma/google-photos-backup/releases/download/v\(version)/\(name)",
                ]],
            ]
        }
        return (try JSONSerialization.data(withJSONObject: list), status)
    }
}
