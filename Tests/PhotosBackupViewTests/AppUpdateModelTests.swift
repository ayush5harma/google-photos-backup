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

    @Test func theNextOpenShowsTheOfferWithoutAskingAgain() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        await model().checkIfDue(now: now)
        let reopened = model()
        await reopened.checkIfDue(now: now.addingTimeInterval(3600))
        #expect(server.asked == 1)
        #expect(reopened.banner?.version == "0.12.0")
        // Once that version is the one running, there is nothing to offer.
        #expect(model(current: "0.12.0").banner == nil)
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
        #expect(self.model().banner?.version == "0.12.0")
    }

    @Test func aSkippedVersionReturnsOnlyForAPersonOrANewerRelease() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let first = model()
        await first.checkIfDue(now: now)
        first.skip()
        #expect(first.banner == nil)
        #expect(first.phase == .idle)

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

    @Test func aWithdrawnReleaseIsNoLongerOffered() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let model = model()
        await model.checkIfDue(now: now)
        server.releases = ["0.11.1"]
        await model.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        #expect(model.banner == nil)
        #expect(model.phase == .idle)
        #expect(self.model().banner == nil)
    }

    @Test func aFailedManualCheckStillSaysSo() async {
        defer { cleanUp() }
        server.status = 403
        let model = model()
        await model.check()
        #expect(model.phase == .failed("Could not check for updates: GitHub answered 403."))
    }

    @Test func updatingARememberedOfferReadsTheListAgainForItsChecksum() async throws {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        await model().checkIfDue(now: now)
        let reopened = model()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let bundle = folder.appendingPathComponent("Photos Backup.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // A backup in progress refuses before anything is asked.
        #expect(await !reopened.install(busy: { true }, replacing: bundle))
        #expect(server.asked == 1)
        #expect(reopened.installFailure == "Wait for the backup to finish, or stop it, then update.")

        #expect(await !reopened.install(busy: { false }, replacing: bundle))
        #expect(server.asked == 2)
        #expect(server.downloads.map(\.lastPathComponent) == ["Photos-Backup-0.12.0-macOS-\(AppUpdateFeed.architecture).dmg"])
        #expect(reopened.installFailure == "The update could not be downloaded: stopped by the test")
        #expect(reopened.banner?.version == "0.12.0", "the offer stays, to try again")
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
