import Foundation
import Network
import PhotosBackupCore
import Testing
@testable import PhotosBackup

/// The automatic check and the offer, against a canned release list: nothing
/// reaches GitHub, and settings go to a suite of their own.
/// Serialized: a finished install holds `AppUpdateHold`, which every check reads.
@MainActor
@Suite(.serialized) struct AppUpdateModelTests {
    private let suite = "gpb-update-model-tests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let server = Server()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
    }

    private func model(current: String = "0.11.1", gate: Gate? = nil, download: Gate? = nil) -> AppUpdateModel {
        var source = AppUpdateModel.Source()
        source.running = current
        let server = server
        source.load = { _ in
            await gate?.pass()
            return try server.answer()
        }
        source.installer.fetch = { asset, _ in
            server.downloaded(asset.url)
            await download?.pass()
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

    @Test func aCheckThatAnswersSaysWhichDownloadIsStillWanted() async {
        defer { cleanUp() }
        let kept = Gathered()
        var source = AppUpdateModel.Source()
        source.running = "0.11.1"
        let server = server
        source.load = { _ in try server.answer() }
        source.tidy = { kept.add($0) }
        let model = AppUpdateModel(source: source, defaults: defaults)

        server.releases = ["0.12.0"]
        await model.check()
        server.status = 403
        await model.check()
        server.status = 200
        server.releases = ["0.11.1"]
        await model.checkIfDue(now: now)

        #expect(kept.all == [server.digest, nil], "a failed check removes nothing")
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
        #expect(server.asked == 1, "a launch by itself asks nothing")
        // The first activation of the new process is its start.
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

    @Test func laterHidesTheOfferUntilTheNextStartOrTheNextDailyCheck() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let model = model()
        await model.checkIfDue(now: now)
        model.later()
        #expect(model.banner == nil)
        // Coming back inside the day asks nothing, so it stays put away.
        await model.checkIfDue(now: now.addingTimeInterval(3600))
        #expect(model.banner == nil)
        // A daily check that fails says nothing new.
        server.status = 403
        await model.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        #expect(model.banner == nil)
        // An app that runs for weeks gets it back from the next one that answers.
        server.status = 200
        await model.checkIfDue(now: now.addingTimeInterval(27 * 3600))
        #expect(model.banner?.version == "0.12.0")

        model.later()
        let restarted = self.model()
        await restarted.checkIfDue(now: now.addingTimeInterval(28 * 3600))
        #expect(restarted.banner?.version == "0.12.0")
    }

    @Test func aSkipOutlastsTheDailyCheckThatEndsALater() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let model = model()
        await model.checkIfDue(now: now)
        model.later()
        model.skip("0.12.0")
        await model.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        #expect(server.asked == 2)
        #expect(model.banner == nil)
    }

    @Test func laterClickedWhileTheDailyCheckIsOnItsWayStillHolds() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let gate = Gate()
        let model = model(gate: gate)
        await model.checkIfDue(now: now)
        gate.close()
        let daily = Task { await model.checkIfDue(now: now.addingTimeInterval(25 * 3600)) }
        await gate.waitForArrival()
        model.later()
        gate.open()
        await daily.value
        #expect(server.asked == 2)
        #expect(model.banner == nil)
    }

    /// A request's own timeout only counts silence; this answer is never silent
    /// for long and never ends.
    @Test func anAnswerThatTricklesInIsGivenUp() async throws {
        defer { cleanUp() }
        let trickle = try await TricklingServer.start()
        defer { trickle.stop() }
        let started = Date()
        await #expect(throws: (any Error).self) {
            try await AppUpdateModel.Source.read(URLRequest(url: trickle.url, timeoutInterval: 20), within: 2)
        }
        #expect(Date().timeIntervalSince(started) < 15)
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
        #expect(model.phase == .failed("Wait for the backup to finish, or stop it, then update."))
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

    @Test func laterEndsTheExceptionAManualCheckMadeForASkippedVersion() async {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let model = model()
        await model.checkIfDue(now: now)
        model.skip("0.12.0")
        await model.check()
        // With no "Later", the daily check leaves what the person asked to see.
        await model.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        #expect(model.banner?.version == "0.12.0")
        model.later()
        await model.checkIfDue(now: now.addingTimeInterval(50 * 3600))
        #expect(server.asked == 4)
        #expect(model.banner == nil)
    }

    @Test func skipAndLaterDoNothingWhileAnUpdateIsUnderWay() async throws {
        defer { cleanUp() }
        server.releases = ["0.12.0"]
        let gate = Gate()
        let model = model(download: gate)
        await model.checkIfDue(now: now)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let bundle = folder.appendingPathComponent("Photos Backup.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        gate.close()
        let update = Task { await model.install(busy: { false }, replacing: bundle) }
        await gate.waitForArrival()
        #expect(model.isWorking)
        model.skip("0.12.0")
        model.later()
        #expect(model.banner?.version == "0.12.0", "the progress stays on screen")
        gate.open()
        _ = await update.value
        #expect(model.banner?.version == "0.12.0")
        await model.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        #expect(model.banner?.version == "0.12.0", "nothing was recorded as skipped")
    }

    /// The new version is in place but the old process is still running: a
    /// second Update would install over a replaced bundle, and its failure
    /// would let backups start there.
    @Test func afterTheSwapNoUpdateIsOfferedAndTheHoldStays() async throws {
        defer { cleanUp() }
        defer { AppUpdateHold.active = false }
        let fixture = try AppUpdateInstallerTests()
        defer { try? FileManager.default.removeItem(at: fixture.installed.deletingLastPathComponent().deletingLastPathComponent()) }
        let image = try fixture.makeImage(version: "0.12.0")
        server.releases = ["0.12.0"]
        server.digest = image.asset.sha256
        let server = server
        var source = AppUpdateModel.Source()
        source.running = "0.11.1"
        source.load = { _ in try server.answer() }
        source.installer = fixture.installer(serving: image.file)
        let copy = source.installer.fetch
        source.installer.fetch = { asset, progress in
            server.downloaded(asset.url)
            // Only the first download arrives.
            guard server.downloads.count == 1 else { throw AppUpdateFailure.downloadFailed("stopped by the test") }
            return try await copy(asset, progress)
        }
        let model = AppUpdateModel(source: source, defaults: defaults)
        await model.check()
        #expect(await model.install(busy: { false }, replacing: fixture.installed))
        #expect(fixture.version(of: fixture.installed) == "0.12.0")
        #expect(AppUpdateHold.active)

        let message = "Photos Backup was updated but could not reopen itself: no Quit and open it again."
        model.report(failure: message)
        #expect(model.phase == .relaunchFailed(message))
        #expect(await !model.install(busy: { false }, replacing: fixture.installed))
        #expect(server.downloads.count == 1)
        await model.check()
        #expect(server.asked == 1, "and no check can offer it again")
        model.later()
        model.skip("0.12.0")
        #expect(model.phase == .relaunchFailed(message))
        #expect(model.banner?.version == "0.12.0", "the guidance stays on screen")
        #expect(AppUpdateHold.active)
    }

    @Test func aCheckByHandLeavesUnreadableSettingsAsTheyAre() async {
        defer { cleanUp() }
        let unreadable = Data("not settings".utf8)
        defaults.set(unreadable, forKey: "updates")
        server.releases = ["0.12.0"]
        let model = model()
        await model.check()
        #expect(model.banner?.version == "0.12.0")
        model.skip("0.12.0")
        #expect(defaults.data(forKey: "updates") == unreadable)
        model.checksAutomatically = false
        #expect(defaults.data(forKey: "updates") != unreadable, "the person's own choice is written")
        #expect(!self.model().checksAutomatically)
    }

    @Test func aSuccessfulAutomaticCheckReplacesAnOldCheckError() async {
        defer { cleanUp() }
        server.status = 403
        let model = model()
        await model.check()
        server.status = 200
        server.releases = ["0.12.0"]
        await model.checkIfDue(now: now)
        #expect(model.phase == .available(version: "0.12.0", page: Server.page("0.12.0"), canInstall: true))

        server.status = 403
        await model.check()
        server.status = 200
        server.releases = ["0.11.1"]
        await model.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        #expect(model.phase == .idle)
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

private final class Gathered: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String?] = []
    func add(_ value: String?) { lock.withLock { values.append(value) } }
    var all: [String?] { lock.withLock { values } }
}

/// What the canned GitHub answers, and what was asked of it.
private final class Server: @unchecked Sendable {
    private let lock = NSLock()
    private var _releases: [String] = []
    private var _status = 200
    private var _digest = String(repeating: "ab", count: 32)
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
    var digest: String {
        get { lock.withLock { _digest } }
        set { lock.withLock { _digest = newValue } }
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
                    "name": name, "size": 1, "digest": "sha256:\(digest)",
                    "browser_download_url": "https://github.com/ayush5harma/google-photos-backup/releases/download/v\(version)/\(name)",
                ]],
            ]
        }
        return (try JSONSerialization.data(withJSONObject: list), status)
    }
}

/// Holds a request until the test lets it through.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var arrived = false

    func close() { lock.withLock { (closed, arrived) = (true, false) } }
    func open() { lock.withLock { closed = false } }

    func pass() async {
        lock.withLock { arrived = true }
        while lock.withLock({ closed }) { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func waitForArrival() async {
        while !lock.withLock({ arrived }) { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

/// A loopback server that sends its answer one byte every half second.
private final class TricklingServer: @unchecked Sendable {
    let url: URL
    private let listener: NWListener

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        url = URL(string: "http://127.0.0.1:\(port)/releases")!
    }

    static func start() async throws -> TricklingServer {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n[".utf8), completion: .idempotent)
            drip(connection, left: 60)
        }
        listener.start(queue: .global())
        while (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        return TricklingServer(listener: listener, port: listener.port!.rawValue)
    }

    /// Half a minute at most, so a client that never gives up still ends.
    private static func drip(_ connection: NWConnection, left: Int) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            guard left > 0 else { return connection.cancel() }
            connection.send(content: Data(" ".utf8), completion: .contentProcessed { error in
                if error == nil { drip(connection, left: left - 1) }
            })
        }
    }

    func stop() { listener.cancel() }
}
