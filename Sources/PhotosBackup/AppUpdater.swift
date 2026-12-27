import AppKit
import CryptoKit
import Foundation
import PhotosBackupCore

enum AppUpdateFailure: Error, Equatable, CustomStringConvertible {
    case notAnAppBundle(String)
    case translocated
    case folderNotWritable(String)
    case downloadFailed(String)
    case hashMismatch(expected: String, actual: String)
    case imageFailed(String)
    case wrongApp(String)
    case wrongVersion(expected: String, found: String)
    case wrongArchitecture(String)
    case signatureInvalid(String)
    case replaceFailed(String)
    case backupStarted

    var description: String {
        switch self {
        case .notAnAppBundle(let path):
            "This copy of Photos Backup is not inside an app bundle (\(path)), so it cannot replace itself."
        case .translocated:
            "macOS is running Photos Backup from a temporary read-only copy. Move Photos Backup to the Applications folder, open it from there and try again."
        case .folderNotWritable(let path):
            "Photos Backup cannot write to \(path). Move the app to a folder you own, or update it by hand."
        case .downloadFailed(let reason):
            "The update could not be downloaded: \(reason)"
        case .hashMismatch(let expected, let actual):
            "The download does not match the checksum GitHub lists for it (expected \(expected.prefix(12))..., got \(actual.prefix(12))...). Nothing was changed."
        case .imageFailed(let reason):
            "The update's disk image could not be opened: \(reason). Nothing was changed."
        case .wrongApp(let found):
            "The update holds a different app (\(found)). Nothing was changed."
        case .wrongVersion(let expected, let found):
            "The update holds version \(found), not \(expected). Nothing was changed."
        case .wrongArchitecture(let wanted):
            "The update is not built for this Mac (\(wanted)). Nothing was changed."
        case .signatureInvalid(let reason):
            "The new version's signature does not verify: \(reason). Nothing was changed."
        case .replaceFailed(let reason):
            "The new version could not be put in place: \(reason)"
        case .backupStarted:
            "A backup started while the update was downloading. Nothing was changed; update when it has finished."
        }
    }
}

/// Replaces the running Photos Backup.app with a newer release: download the
/// release's disk image, check its checksum, copy the app out of it, check it
/// is Photos Backup at the expected version for this Mac with a valid
/// signature, move the old bundle to the Trash and the new one into its place.
///
/// What this can and cannot promise: releases are ad hoc signed, so there is
/// no developer identity to pin. The checks tie the image to what GitHub lists
/// for the release (github.com over https, and the SHA-256 GitHub recorded at
/// upload), the same trust as downloading the image from the release page.
struct AppUpdateInstaller: Sendable {
    static let bundleIdentifier = "io.github.ayush5harma.PhotosBackup"
    static let appName = "Photos Backup.app"
    static let workPrefix = ".photos-backup-update-"
    /// Photos-Backup-0.6.4-macOS-arm64.dmg is 42 MB; the cap only stops a runaway answer.
    static let maxBytes: Int64 = 600 * 1024 * 1024

    enum Step: Equatable, Sendable {
        case downloading(Double?)
        case verifying
        case installing
    }

    typealias Fetch = @Sendable (_ asset: AppUpdateAsset, _ progress: @escaping @Sendable (Double?) -> Void) async throws -> URL
    typealias SignatureCheck = @Sendable (_ bundle: URL) throws -> Void
    typealias TrashMove = @Sendable (_ bundle: URL) throws -> URL?

    var fetch: Fetch = AppUpdateDownload.fetch
    var checkSignature: SignatureCheck = AppUpdateInstaller.codesignVerify
    var trash: TrashMove = AppUpdateInstaller.moveToTrash
    var architecture = AppUpdateFeed.architecture

    /// Refusals that need no download to find out.
    static func checkReplaceable(_ bundle: URL) throws {
        guard bundle.pathExtension == "app" else { throw AppUpdateFailure.notAnAppBundle(bundle.path) }
        // Gatekeeper runs a quarantined app that was never moved from a randomised
        // read-only mount; replacing that copy would change nothing the person keeps.
        guard !bundle.path.contains("/AppTranslocation/") else { throw AppUpdateFailure.translocated }
        let folder = bundle.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: folder.path) else {
            throw AppUpdateFailure.folderNotWritable(folder.path)
        }
    }

    /// Returns once the new version is in place at `bundle`. The caller relaunches.
    /// `stillIdle` is asked right before the swap: a backup that started during
    /// the download runs the Python inside the bundle about to be replaced.
    func install(
        version: String, asset: AppUpdateAsset, replacing bundle: URL,
        stillIdle: @Sendable () async -> Bool = { true },
        report: @escaping @Sendable (Step) -> Void = { _ in }
    ) async throws {
        try Self.checkReplaceable(bundle)
        report(.downloading(0))
        let image = try await fetch(asset) { report(.downloading($0)) }
        defer { try? FileManager.default.removeItem(at: image) }

        report(.verifying)
        let actual = try Self.sha256(of: image)
        guard actual == asset.sha256.lowercased() else {
            throw AppUpdateFailure.hashMismatch(expected: asset.sha256, actual: actual)
        }
        // Copied out beside the bundle it replaces: the last step is then a
        // rename on one volume, which cannot leave half an app behind.
        let folder = bundle.deletingLastPathComponent()
        // A copy left by an update that was cut off (a crash, a power cut) would
        // otherwise sit hidden beside the app for good.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(Self.workPrefix) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        let work = folder.appendingPathComponent("\(Self.workPrefix)\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        let fresh = try Self.copyApp(from: image, into: work)
        try Self.checkIdentity(of: fresh, version: version, architecture: architecture)
        try checkSignature(fresh)

        guard await stillIdle() else { throw AppUpdateFailure.backupStarted }
        report(.installing)
        let trashed: URL?
        do {
            trashed = try trash(bundle)
        } catch {
            throw AppUpdateFailure.replaceFailed("the current version could not be moved to the Trash (\(error.localizedDescription))")
        }
        do {
            try FileManager.default.moveItem(at: fresh, to: bundle)
        } catch {
            // Put the old one back, so a failure never leaves the person without the app.
            if let trashed { try? FileManager.default.moveItem(at: trashed, to: bundle) }
            throw AppUpdateFailure.replaceFailed(error.localizedDescription)
        }
    }

    // MARK: Steps

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Mounts the image where Finder does not show it, copies the app out and
    /// unmounts again. scripts/package-release.sh makes the image: an HFS+
    /// volume holding "Photos Backup.app" and a link to /Applications.
    static func copyApp(from image: URL, into work: URL) throws -> URL {
        let mount = FileManager.default.temporaryDirectory.appendingPathComponent("photos-backup-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: mount) }
        let attach = try run("/usr/bin/hdiutil", ["attach", image.path, "-readonly", "-nobrowse", "-noautoopen", "-noverify", "-mountpoint", mount.path])
        guard attach.status == 0 else { throw AppUpdateFailure.imageFailed(attach.errorLine) }
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
        let source = mount.appendingPathComponent(appName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: source.appendingPathComponent("Contents/Info.plist").path) else {
            throw AppUpdateFailure.imageFailed("it holds no \(appName)")
        }
        let fresh = work.appendingPathComponent(appName, isDirectory: true)
        // ditto keeps symlinks, permissions and extended attributes, which the
        // signature of the bundled Python covers.
        let copy = try run("/usr/bin/ditto", [source.path, fresh.path])
        guard copy.status == 0 else { throw AppUpdateFailure.imageFailed(copy.errorLine) }
        return fresh
    }

    static func checkIdentity(of bundle: URL, version: String, architecture: String) throws {
        guard let found = Bundle(url: bundle), let info = found.infoDictionary else {
            throw AppUpdateFailure.wrongApp("an app without a readable Info.plist")
        }
        let identifier = info["CFBundleIdentifier"] as? String ?? "no bundle id"
        guard identifier == bundleIdentifier else { throw AppUpdateFailure.wrongApp(identifier) }
        let short = info["CFBundleShortVersionString"] as? String ?? "none"
        guard short == version else { throw AppUpdateFailure.wrongVersion(expected: version, found: short) }
        // An architecture this code does not know is refused, not read as Intel.
        let known = ["arm64": NSBundleExecutableArchitectureARM64, "x86_64": NSBundleExecutableArchitectureX86_64]
        guard let wanted = known[architecture], (found.executableArchitectures ?? []).contains(NSNumber(value: wanted)) else {
            throw AppUpdateFailure.wrongArchitecture(architecture)
        }
    }

    static let moveToTrash: TrashMove = { bundle in
        var resulting: NSURL?
        try FileManager.default.trashItem(at: bundle, resultingItemURL: &resulting)
        return resulting as URL?
    }

    static let codesignVerify: SignatureCheck = { bundle in
        let result = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path])
        guard result.status == 0 else { throw AppUpdateFailure.signatureInvalid(result.errorLine) }
    }

    struct ToolResult {
        let status: Int32
        let errorLine: String
    }

    static func run(_ tool: String, _ arguments: [String]) throws -> ToolResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        // Read before waiting: a tool that fills the pipe would otherwise never exit.
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? "exit \(process.terminationStatus)"
        return ToolResult(status: process.terminationStatus, errorLine: text)
    }
}

/// The live download: https on every redirect, a size cap, progress as a
/// fraction when the server says how much is coming.
enum AppUpdateDownload {
    static let fetch: AppUpdateInstaller.Fetch = { asset, progress in
        try await Delegate(asset: asset, progress: progress, allowInsecureHost: nil).download()
    }

    /// A debug build's fixture on loopback is plain http; nothing else may be.
    static func fetch(allowingInsecureHost host: String) -> AppUpdateInstaller.Fetch {
        { asset, progress in try await Delegate(asset: asset, progress: progress, allowInsecureHost: host).download() }
    }

    private final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let asset: AppUpdateAsset
        private let progress: @Sendable (Double?) -> Void
        private let allowInsecureHost: String?
        private let lock = NSLock()
        private var continuation: CheckedContinuation<URL, Error>?
        private var result: Result<URL, Error>?

        init(asset: AppUpdateAsset, progress: @escaping @Sendable (Double?) -> Void, allowInsecureHost: String?) {
            self.asset = asset
            self.progress = progress
            self.allowInsecureHost = allowInsecureHost
        }

        func download() async throws -> URL {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 30 * 60
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    lock.withLock { self.continuation = continuation }
                    session.downloadTask(with: asset.url).resume()
                }
            } onCancel: {
                session.invalidateAndCancel()
            }
        }

        private func allowed(_ url: URL?) -> Bool {
            guard let url else { return false }
            if url.scheme == "https" { return true }
            return allowInsecureHost != nil && url.scheme == "http" && url.host == allowInsecureHost
        }

        private func finish(_ outcome: Result<URL, Error>) {
            let waiting: CheckedContinuation<URL, Error>? = lock.withLock {
                guard result == nil else { return nil }
                result = outcome
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(with: outcome)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(allowed(request.url) ? request : nil)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if totalBytesWritten > AppUpdateInstaller.maxBytes {
                downloadTask.cancel()
                finish(.failure(AppUpdateFailure.downloadFailed("it is larger than \(AppUpdateInstaller.maxBytes / 1024 / 1024) MB")))
                return
            }
            let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (asset.size ?? 0)
            progress(expected > 0 ? min(1, Double(totalBytesWritten) / Double(expected)) : nil)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200, allowed(response.url) else {
                let status = (downloadTask.response as? HTTPURLResponse)?.statusCode
                finish(.failure(AppUpdateFailure.downloadFailed(status.map { "the server answered \($0)" } ?? "no answer")))
                return
            }
            // The system deletes `location` when this method returns.
            let kept = FileManager.default.temporaryDirectory.appendingPathComponent("photos-backup-update-\(UUID().uuidString).dmg")
            do {
                try FileManager.default.moveItem(at: location, to: kept)
                finish(.success(kept))
            } catch {
                finish(.failure(AppUpdateFailure.downloadFailed(error.localizedDescription)))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error { finish(.failure(AppUpdateFailure.downloadFailed(error.localizedDescription))) }
        }
    }
}

/// A release list GitHub refused to serve (its rate limit, or an outage).
private struct AppUpdateRefused: Error { let status: Int }

/// What Settings and the main window's banner show about updates, and the
/// steps behind their buttons. 2026-12-27: the app also looks by itself when
/// it is brought forward (`checkIfDue`); it never downloads or installs
/// anything without a click.
@MainActor
@Observable
final class AppUpdateModel {
    enum Phase: Equatable {
        case idle
        case checking
        case upToDate(String)
        /// `canInstall` is false when the release lists no disk image for this
        /// Mac that can be checked; the row then only links to the release.
        case available(version: String, page: URL, canInstall: Bool)
        case downloading(Double?)
        case verifying
        case installing
        /// The new version is in place; the running process is still the old one.
        case installed(String)
        /// Likewise, and it could not reopen itself: what to do about it.
        case relaunchFailed(String)
        case failed(String)
    }

    private(set) var phase = Phase.idle
    /// The newest release found since the app started, shown or not.
    private(set) var offer: AppUpdateOffer?
    /// Why an Update did not happen, for the banner. A check that fails says
    /// so only in Settings, and only when a person asked for it.
    private(set) var installFailure: String?
    private var preferences: AppUpdatePreferences {
        // A write that fails leaves what was there: setting nil would erase it.
        didSet {
            if !keepsStored, let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Self.key) }
        }
    }
    /// What is stored cannot be read, so no check writes over it: only the
    /// person's own use of the switch replaces it.
    @ObservationIgnored private var keepsStored = false
    /// "Later": in memory, so it ends when the app is next started, and at the
    /// next daily check, for an app that runs in the menu bar for weeks.
    private var putOff: String?
    private var askedByPerson = false
    @ObservationIgnored private var download: (version: String, asset: AppUpdateAsset)?
    /// Counts what a person has started, so that an automatic check answering
    /// late does not overwrite it.
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var checkingByItself = false
    @ObservationIgnored private var hasLooked = false
    @ObservationIgnored private let source: Source
    @ObservationIgnored private let defaults: UserDefaults
    private static let key = "updates"

    /// Where the release list comes from. Releases always ask GitHub; a debug
    /// build inside a PHOTOS_BACKUP_SANDBOX run may name a fixture on loopback
    /// (scripts/update-e2e.sh), so the whole path can be run before a release
    /// that carries the updater exists.
    struct Source {
        var list = AppUpdateFeed.releases
        var assetScheme = "https"
        var assetHost = AppUpdateFeed.assetHost
        var installer = AppUpdateInstaller()
        /// The version this copy is.
        var running = AppUpdateModel.currentVersion
        /// The list's bytes and the status they came with.
        var load: @Sendable (URLRequest) async throws -> (Data, Int) = { try await Source.read($0) }

        /// `within` bounds the whole answer: a request's own timeout only
        /// counts silence, so an answer that trickled in would leave a check
        /// under way for good.
        static func read(_ request: URLRequest, within seconds: TimeInterval = 30) async throws -> (Data, Int) {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForResource = seconds
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }

        static var current: Source {
            #if DEBUG
            if AppEnvironment.isSandboxed, let raw = ProcessInfo.processInfo.environment["PHOTOS_BACKUP_UPDATE_FEED"],
               let url = URL(string: raw), url.scheme == "http", let host = url.host, host == "127.0.0.1" {
                var installer = AppUpdateInstaller()
                installer.fetch = AppUpdateDownload.fetch(allowingInsecureHost: host)
                return Source(list: url, assetScheme: "http", assetHost: host, installer: installer)
            }
            #endif
            return Source()
        }
    }

    init(source: Source = .current, defaults: UserDefaults = AppEnvironment.defaults) {
        self.source = source
        self.defaults = defaults
        (preferences, keepsStored) = Self.stored(in: defaults)
    }

    /// Something stored that cannot be read may have had the switch off, so it
    /// reads as off: nothing is asked until the person says.
    private static func stored(in defaults: UserDefaults) -> (AppUpdatePreferences, unreadable: Bool) {
        var fresh = AppUpdatePreferences()
        guard defaults.object(forKey: key) != nil else { return (fresh, false) }
        if let data = defaults.data(forKey: key), let read = try? JSONDecoder().decode(AppUpdatePreferences.self, from: data) {
            return (read, false)
        }
        fresh.automatic = false
        return (fresh, true)
    }

    /// The offer the main window puts at its top, if any.
    var banner: AppUpdateOffer? {
        // What to do after a failed relaunch is not an offer to put off.
        if case .relaunchFailed = phase { return offer }
        guard let offer, offer.shows(running: source.running, skipped: preferences.skippedVersion,
                                     later: putOff, askedByPerson: askedByPerson) else { return nil }
        return offer
    }

    var checksAutomatically: Bool {
        get { preferences.automatic }
        set {
            keepsStored = false
            preferences.automatic = newValue
        }
    }

    /// Also ends what a check by hand showed despite a skip.
    func later() {
        guard !isWorking, !isReplaced else { return }
        putOff = offer?.version
        askedByPerson = false
        installFailure = nil
    }

    /// `version` is the one whose notes were read: a newer one found while
    /// they were open is still news.
    func skip(_ version: String) {
        guard !isWorking, !isReplaced else { return }
        preferences.skippedVersion = version
        guard version == offer?.version else { return }
        askedByPerson = false
        installFailure = nil
        if case .available = phase { phase = .idle }
    }

    /// The relaunch after a finished install failed: the new version is in
    /// place, and the person has to open it themselves.
    func report(failure message: String) {
        phase = .relaunchFailed(message)
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        installFailure = message
    }

    /// The new version is where this one was. Nothing may be checked for,
    /// offered or installed by this process again: a second install that failed
    /// would release `AppUpdateHold` and let a backup start in a replaced bundle.
    var isReplaced: Bool {
        switch phase {
        case .installed, .relaunchFailed: true
        case .idle, .checking, .upToDate, .available, .downloading, .verifying, .installing, .failed: false
        }
    }

    var isWorking: Bool {
        switch phase {
        case .checking, .downloading, .verifying, .installing: true
        case .idle, .upToDate, .available, .installed, .relaunchFailed, .failed: false
        }
    }

    nonisolated static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Development build"
    }

    /// The check a person asks for: it says what it found, or why it could not.
    func check() async {
        guard !isWorking, !isReplaced else { return }
        asked += 1
        phase = .checking
        installFailure = nil
        do {
            phase = keep(try await ask())
            putOff = nil
            askedByPerson = true
        } catch {
            phase = .failed(Self.checkFailure(error))
        }
    }

    /// The automatic check: only when one is due, and silent when it fails.
    func checkIfDue(now: Date = Date()) async {
        let atStart = !hasLooked
        hasLooked = true
        // A development build has no version to compare, so it asks nothing.
        guard preferences.isCheckDue(now: now, atStart: atStart, running: source.running), AppVersion(source.running) != nil,
              !checkingByItself, !isWorking, !AppUpdateHold.active else { return }
        checkingByItself = true
        defer { checkingByItself = false }
        let before = asked
        let putOffThen = putOff
        let found = try? await ask()
        preferences.checked(at: now, succeeded: found != nil)
        guard let found, before == asked, !isWorking else { return }
        // The day's answer ends a "Later" clicked before it was asked for.
        if putOff == putOffThen { putOff = nil }
        let previous = offer?.version
        let result = keep(found)
        // Why an older version was not installed says nothing about this one.
        if installFailure != nil, offer?.version != previous {
            installFailure = nil
            phase = .idle
        }
        // Settings keeps what it was saying unless there is news for it: a
        // version on offer and not skipped, or one that is no longer there.
        let news = offer?.shows(running: source.running, skipped: preferences.skippedVersion,
                                later: nil, askedByPerson: askedByPerson) == true
        switch phase {
        case .idle, .upToDate, .available:
            if news { phase = result } else if case .available = phase { phase = .idle }
        case .failed where installFailure == nil:
            // "Could not check" is out of date once a check has answered.
            phase = news ? result : .idle
        case .checking, .downloading, .verifying, .installing, .installed, .relaunchFailed, .failed:
            break
        }
    }

    private func ask() async throws -> (check: AppUpdateCheck, notes: AppReleaseNotes) {
        var request = URLRequest(url: source.list, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, status) = try await source.load(request)
        guard status == 200 else { throw AppUpdateRefused(status: status) }
        return try await Self.parse(data, running: source.running, scheme: source.assetScheme, host: source.assetHost)
    }

    /// Off the main thread: the notes are remote text of any shape, and reading
    /// them must not stall the window.
    private nonisolated static func parse(_ data: Data, running: String, scheme: String,
                                          host: String) async throws -> (check: AppUpdateCheck, notes: AppReleaseNotes) {
        let check = try AppUpdateFeed.evaluate(data, current: running, assetScheme: scheme, assetHost: host)
        var notes = AppReleaseNotes(releases: [], wasCut: false)
        if case .available(let version, _, _) = check {
            notes = try AppUpdateFeed.notes(data, current: running, offered: version)
        }
        return (check, notes)
    }

    /// Keeps what a check found, for the banner and the next launch, and says
    /// what Settings would show for it.
    private func keep(_ found: (check: AppUpdateCheck, notes: AppReleaseNotes)) -> Phase {
        switch found.check {
        case .upToDate(let current):
            offer = nil
            preferences.newestFound = nil
            download = nil
            return .upToDate(current)
        case .available(let version, let page, let asset):
            offer = AppUpdateOffer(version: version, page: page, canInstall: asset != nil, notes: found.notes)
            preferences.newestFound = version
            download = asset.map { (version, $0) }
            return .available(version: version, page: page, canInstall: asset != nil)
        }
    }

    private static func checkFailure(_ error: Error) -> String {
        let reason = switch error {
        case let error as AppUpdateRefused: "GitHub answered \(error.status)."
        case let error as AppUpdateCheckError: error.description
        default: error.localizedDescription
        }
        return "Could not check for updates: \(reason)"
    }

    /// Downloads, checks and installs the offered version over `bundle`.
    /// True when the new version is in place and the app should relaunch.
    /// `busy` says whether a backup or archive is running: a swap under one
    /// would pull the bundled Python out from under the uploader process.
    @discardableResult
    func install(busy: @escaping @MainActor @Sendable () -> Bool, replacing bundle: URL = Bundle.main.bundleURL) async -> Bool {
        guard !isWorking, !isReplaced, let download else { return false }
        asked += 1
        installFailure = nil
        guard !busy() else {
            fail("Wait for the backup to finish, or stop it, then update.")
            return false
        }
        phase = .downloading(nil)
        do {
            try await source.installer.install(
                version: download.version, asset: download.asset, replacing: bundle,
                stillIdle: {
                    await MainActor.run {
                        // Checked and closed in one step on the main actor: the
                        // swap runs off it, and the half-hourly timer could
                        // otherwise start a backup in the bundle being moved.
                        guard !busy() else { return false }
                        AppUpdateHold.active = true
                        return true
                    }
                },
                report: { step in
                    Task { @MainActor [weak self] in
                        // Reports hop here one by one; one that lands after the
                        // final state must not overwrite it.
                        guard let self, self.isWorking else { return }
                        switch step {
                        case .downloading(let fraction): self.phase = .downloading(fraction)
                        case .verifying: self.phase = .verifying
                        case .installing: self.phase = .installing
                        }
                    }
                })
            phase = .installed(download.version)
            return true
        } catch let failure as AppUpdateFailure {
            fail(failure.description)
        } catch {
            fail("The update could not be installed: \(error.localizedDescription)")
        }
        // The old app is still in place, so it may work again.
        AppUpdateHold.active = false
        return false
    }
}

/// Opens the bundle now on disk as a new process and ends this one.
/// Set from the moment an update has found the app idle and is about to
/// replace it, until the process ends: every way a run starts checks it, so
/// nothing begins in a bundle that is being moved or has been replaced. It is
/// cleared only when the update fails with the old app still in place.
@MainActor
enum AppUpdateHold {
    static var active = false
}

@MainActor
enum AppRelauncher {
    /// `activates` is false only for the verification run, which must not take
    /// the keyboard from whoever is working.
    static func relaunch(_ bundle: URL = Bundle.main.bundleURL, activates: Bool = true, onFailure: @escaping @MainActor (String) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        // Without this LaunchServices only activates the process already running
        // under this bundle id: the old one.
        configuration.createsNewApplicationInstance = true
        configuration.activates = activates
        #if DEBUG
        // A sandboxed debug run reopens inside the same sandbox, never on the real data.
        let inherited = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("PHOTOS_BACKUP_") }
        if !inherited.isEmpty { configuration.environment = inherited }
        #endif
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { _, error in
            Task { @MainActor in
                if let error {
                    onFailure("Photos Backup was updated but could not reopen itself: \(error.localizedDescription) Quit and open it again.")
                    return
                }
                NSApp.terminate(nil)
                // Reached only when the quit was refused or put off. The new copy
                // is running, so two must not stay: Eider's updater, built the
                // same way, kept its old copy open beside the new one when AppKit
                // refused terminate: with a sheet attached (measured 2026-12-01).
                // The wait is longer than the 15 s the quit path gives a run to
                // stop; the delegate's last work (stop the helpers, save the
                // records) is then asked for directly.
                try? await Task.sleep(for: .seconds(20))
                NSApp.delegate?.applicationWillTerminate?(Notification(name: NSApplication.willTerminateNotification))
                exit(0)
            }
        }
    }
}

#if DEBUG
/// `--update-now <status file>`: check, install and relaunch with no clicks,
/// writing one line to the status file: what Check for Updates followed by
/// Update and Relaunch does, for scripts/update-e2e.sh. Debug builds inside a
/// PHOTOS_BACKUP_SANDBOX run only, like every other test hook: a copy on the
/// real data would read the real accounts and keychain as it starts.
@MainActor
enum AppUpdateRun {
    static func statusFile(from arguments: [String]) -> URL? {
        guard AppEnvironment.isSandboxed, let index = arguments.firstIndex(of: "--update-now"),
              arguments.indices.contains(index + 1) else { return nil }
        return URL(fileURLWithPath: arguments[index + 1])
    }

    static func run(_ model: AppUpdateModel, status: URL) async {
        func finish(_ text: String) {
            try? Data((text + "\n").utf8).write(to: status, options: .atomic)
        }
        let current = AppUpdateModel.currentVersion
        await model.check()
        switch model.phase {
        case .available(let version, _, true):
            if await model.install(busy: { false }) {
                finish("updated \(current) -> \(version)")
                // The real-release run: the release build it installed ignores
                // the sandbox, so it must not be started.
                if ProcessInfo.processInfo.environment["PHOTOS_BACKUP_UPDATE_NO_RELAUNCH"] == "1" { exit(0) }
                AppRelauncher.relaunch(activates: false) { message in
                    finish("failed: \(message)")
                    exit(1)
                }
                return
            }
            if case .failed(let message) = model.phase { finish("failed: \(message)") } else { finish("failed: the update did not finish") }
        case .available(let version, _, false):
            finish("failed: release \(version) lists no disk image for this Mac with a checksum")
        case .upToDate(let version):
            finish("up to date at \(version)")
        case .failed(let message):
            finish("failed: \(message)")
        default:
            finish("failed: the check did not finish")
        }
        exit(0)
    }
}
#endif
