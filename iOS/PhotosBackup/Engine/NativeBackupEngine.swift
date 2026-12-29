import Foundation
import Observation
import PhotosBackupCore
import UIKit

/// What the background coordinator and the screen follow of a run.
@MainActor
protocol BackupRunObserver: AnyObject {
    func runStarted(personStarted: Bool)
    func runProgressed(done: Int, total: Int, waiting: WaitReason?, reading: Bool)
    /// `anotherFollows`: the next run starts in the same turn.
    func runEnded(anotherFollows: Bool)
}

/// One account's part of a run.
@MainActor
final class EngineLane {
    let account: String
    let title: String
    let upload: UploadLane
    let client: any GooglePhotosUploading
    let isPrimary: Bool
    var record: RunRecord
    var tally = RunTally()
    var halted = false
    var lastError: String?
    var failedAssets: Set<String> = []
    var failedAlbums: Set<String> = []
    var albumAddsThisRun: [String: Int] = [:]
    var heldAlbumsLogged: Set<String> = []
    /// Its album steps, one at a time.
    let filing = Turn()

    init(account: String, title: String, upload: UploadLane, client: any GooglePhotosUploading, isPrimary: Bool, record: RunRecord) {
        self.account = account
        self.title = title
        self.upload = upload
        self.client = client
        self.isPrimary = isPrimary
        self.record = record
    }
}

/// An item that failed for its run, until Retry or a later run releases it.
private struct Failure {
    let account: String
    let assetID: String
    let message: String
    let retryable: Bool
    /// Chosen by hand, so no album pass will plan it again: only Retry does.
    let picked: Bool
}

/// A backup over the albums, waiting for a run of picks alone to end.
private struct AlbumRequest {
    let destination: BackupDestination
    let trigger: RunTrigger
    var overriding: Bool
}

/// A batch exported once, for every account that planned its assets.
struct StagedBatch {
    var items: [String: StagedItem] = [:]
    var primaryOnly: Set<String> = []
    var stamps: [String: EditStamp] = [:]
    var failures: [String: String] = [:]
    var bytes: Int64 = 0
    let directory: URL

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

/// The iOS backup engine: the Mac BackupEngine's run (Sources/PhotosBackup/
/// BackupEngine.swift) with the native client in place of the bridge.
///
/// Each pass plans every account with BackupPlanner (the Mac's arguments),
/// merges the plans into a SharedPass so each photo is exported and hashed
/// once, and prepares the batches ahead of the uploads (StagedFeed,
/// StagedWindow) while each account sends them through its own UploadLane
/// (Core: dedupe, uploads, batched commits, retries, Google's holds). An
/// account begins a batch once the files of the one before are up, and does
/// not wait for a slower account.
/// Album steps go through AlbumMirroring. Choose Photos queues its items per
/// account (PickQueue): they go first in a run, or in a run of their own that
/// takes no albums. Records are written through the
/// AppModel's AccountLibrary/AccountsStore at most about once a second, at
/// every batch's end, on pause and stop, and when the app leaves the front.
@MainActor
@Observable
final class NativeBackupEngine: BackupEngine {
    private(set) var status = BackupEngineStatus()

    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private let makeClient: (GooglePhotosCredential) -> any GooglePhotosUploading
    @ObservationIgnored weak var observer: BackupRunObserver?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The phone fell below its free-space floor while exporting.
    @ObservationIgnored private var lowOnSpace = false
    /// This run's time by part, and what has been logged of it.
    @ObservationIgnored private var timer = RunTimer()
    /// Pauses asked for, so a pass interrupted by one is known even when the
    /// run was resumed before the pass ended.
    @ObservationIgnored private var pauses = 0
    @ObservationIgnored private var uplink = UplinkMeter()
    @ObservationIgnored private var loggedTiming = RunTiming().totals(at: .now)
    @ObservationIgnored private(set) var lanes: [EngineLane] = []
    @ObservationIgnored private var destination: BackupDestination = .chosen
    @ObservationIgnored private var trigger: RunTrigger = .manual
    @ObservationIgnored private var overridesConditions = false
    @ObservationIgnored private var failures: [String: Failure] = [:]
    @ObservationIgnored private var retryRequested = false
    /// Retry asked for an album item while a run of picks alone was going.
    @ObservationIgnored private var retryNeedsAlbums = false
    @ObservationIgnored private var picks = PickQueue()
    /// Picker files for picks PhotoKit cannot see, until Google has them.
    @ObservationIgnored private var pickedFiles: [String: URL] = [:]
    /// The WhatsApp items this run may take, read as it started, and their
    /// folder, whose access is held until the run ends (files are sent in
    /// place).
    @ObservationIgnored private var chatSource: WhatsAppSource?
    @ObservationIgnored private var chatFolder: URL?
    /// The folder could not be read: not tried again in this run.
    @ObservationIgnored private var chatsLeft = false
    /// SHA-1s of the Photos items this run had in hand: never archived.
    @ObservationIgnored private var photoHashes: Set<Data> = []
    @ObservationIgnored private var chatCache: (on: Set<String>, albums: [AlbumSnapshot])?
    /// Whether this run takes the selected albums, or the picks alone.
    @ObservationIgnored private var takesAlbums = true
    /// Backups asked for while picks alone were going or paused: they start
    /// after them, one after another.
    @ObservationIgnored private var albumsAfter: [AlbumRequest] = []
    /// The person picked photos since this run started (see following).
    @ObservationIgnored private var pickedSinceStart = false
    @ObservationIgnored private var dirty: Set<String> = []
    @ObservationIgnored private var lastSave = Date.distantPast
    @ObservationIgnored private var waits: [String: WaitReason] = [:]
    @ObservationIgnored private var announced = false
    @ObservationIgnored private var limitedNoted = false
    @ObservationIgnored private var expired = false
    /// iOS took the time while the run was still meant to be going: not
    /// after a Stop or a Pause.
    @ObservationIgnored private var cutShort = false
    @ObservationIgnored private var unstartedReason: String?
    @ObservationIgnored private var lastLoggedFailure: [String: String] = [:]
    /// The hold each account last announced, so each new one is logged once.
    @ObservationIgnored private var announcedHolds: [String: Date] = [:]

    /// A phone's pass: 20 photos a batch (one commit request each). Uploads
    /// at once per account: UplinkRule (the Mac allows 32 on a wired uplink).
    /// What is prepared ahead: StagedWindow.
    static let batchSize = GooglePhotosClient.commitBatchSize
    private static let exportWaiter = "export"

    init(model: AppModel, makeClient: @escaping (GooglePhotosCredential) -> any GooglePhotosUploading) {
        self.model = model
        // The engine's only way to Google: every client announces its writes.
        self.makeClient = { AnnouncedUploader(makeClient($0)) }
    }

    private var shouldHalt: Bool { status.phase == .stopping || status.phase == .pausing || Task.isCancelled }

    // MARK: - Controls

    /// Replicate holds every account it reads or fills; the two never overlap.
    /// Every way into a run asks this first.
    private func refusedByReplicate(_ trigger: RunTrigger) -> Bool {
        guard model.isReplicating else { return false }
        if !trigger.isAutomatic { model.log(.run, "No backup was started: Replicate is running. Start it again once Replicate ends.") }
        return true
    }

    func backUpNow(to destination: BackupDestination, trigger: RunTrigger, overridingConditions: Bool) {
        guard !refusedByReplicate(trigger) else { return }
        guard task == nil else {
            if status.phase == .pausing { status.phase = .running }
            // Asked for in person while an automatic run holds for battery or
            // Wi-Fi: the person's choice wins, as on the Mac.
            if overridingConditions { overridesConditions = true }
            if !takesAlbums { queueAlbums(destination, trigger: trigger, overriding: overridingConditions) }
            return
        }
        start(destination, trigger: trigger, overridingConditions: overridingConditions)
    }

    var takesOnlyPicks: Bool { !takesAlbums && (task != nil || status.phase == .paused) }

    func backUpAfterPicks(to destination: BackupDestination) {
        queueAlbums(destination, trigger: .manual, overriding: true)
    }

    private func queueAlbums(_ destination: BackupDestination, trigger: RunTrigger, overriding: Bool) {
        if let index = albumsAfter.firstIndex(where: { $0.destination == destination }) {
            albumsAfter[index].overriding = albumsAfter[index].overriding || overriding
        } else {
            albumsAfter.append(AlbumRequest(destination: destination, trigger: trigger, overriding: overriding))
        }
    }

    /// A removed account's picks and picker files go with it.
    func forget(account: String) {
        picks.drop(for: account) { _ in true }
        failures = failures.filter { $0.value.account != account }
        status.failedCount = failures.count
        discardPickedFiles()
    }

    /// Choose Photos. A run going takes the picks at its next pass, and, as
    /// on the Mac, goes ahead whatever "When to back up" says; a paused one
    /// carries on with them; otherwise the picks get a run of their own.
    func backUp(picked targets: [PickTarget], files: [String: URL]) {
        guard !refusedByReplicate(.picker) else { return files.values.forEach(PickedFile.discard) }
        for (id, url) in files {
            if let old = pickedFiles[id], old != url { PickedFile.discard(old) }
            pickedFiles[id] = url
        }
        for target in targets {
            picks.add(target.assetIDs, for: target.account)
            for id in target.assetIDs { failures[Self.row(target.account, id)] = nil }
        }
        status.failedCount = failures.count
        if task == nil {
            start(destination, trigger: .picker, overridingConditions: true, takesAlbums: status.phase == .paused && takesAlbums)
        } else {
            if status.phase == .pausing { status.phase = .running }
            overridesConditions = true
        }
        pickedSinceStart = true
    }

    /// Whether the run in progress (or paused) goes to this account.
    func isSending(to account: String) -> Bool {
        (task != nil || status.phase == .paused) && lanes.contains { $0.account == account }
    }

    /// Stop, then wait (at most 15 s) until the run has recorded what it got.
    func stopAndWait() async {
        guard task != nil else {
            if status.phase == .paused { stop() }
            return
        }
        stop()
        let deadline = ContinuousClock.now + .seconds(15)
        while task != nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
    }

    func pause() {
        if status.phase == .running || status.phase.isWaiting {
            status.phase = .pausing
            pauses += 1
        }
    }

    func resume() {
        guard status.phase == .paused || status.phase == .pausing, !refusedByReplicate(.manual) else { return }
        if task != nil {
            status.phase = .running
            return
        }
        status.phase = .idle
        start(destination, trigger: .manual, overridingConditions: true, takesAlbums: takesAlbums)
    }

    /// Uploads in flight are abandoned (the next run's hash check finds any
    /// Google kept); every key already reported is recorded and saved. Picks
    /// still waiting are dropped, as on the Mac.
    func stop() {
        picks.removeAll()
        albumsAfter = []
        cancelRun()
        discardPickedFiles()
    }

    private func cancelRun() {
        retryRequested = false
        guard task != nil else {
            status.phase = .idle
            return
        }
        status.phase = .stopping
        task?.cancel()
    }

    func retryFailed() {
        guard status.phase != .stopping, !refusedByReplicate(.retry) else { return }
        let retryable = failures.filter(\.value.retryable)
        guard !retryable.isEmpty else { return }
        var needsAlbums = false
        for (key, failure) in retryable {
            failures[key] = nil
            if failure.picked {
                picks.add([failure.assetID], for: failure.account)
            } else {
                needsAlbums = true
            }
        }
        status.failedCount = failures.count
        if task == nil {
            // Retrying picks alone must not start an album backup.
            start(destination, trigger: .retry, overridingConditions: true,
                  takesAlbums: needsAlbums || (status.phase == .paused && takesAlbums))
        } else {
            retryRequested = true
            retryNeedsAlbums = retryNeedsAlbums || needsAlbums
        }
    }

    /// iOS took the background time back: stop where the run is and save.
    /// Picks wait for the next run; nobody asked for them to be dropped.
    func expire() {
        guard task != nil else { return }
        if status.phase != .stopping, status.phase != .pausing, status.phase != .paused { cutShort = true }
        expired = true
        pickedSinceStart = false
        albumsAfter = []
        cancelRun()
        saveAll()
    }

    /// The app left the front: write what is in memory now.
    func saveNow() { saveAll() }

    private func start(_ destination: BackupDestination, trigger: RunTrigger, overridingConditions: Bool,
                       takesAlbums: Bool = true) {
        self.takesAlbums = takesAlbums
        self.destination = destination
        self.trigger = trigger
        overridesConditions = overridingConditions
        expired = false
        cutShort = false
        lowOnSpace = false
        // A run over the albums plans every selected item afresh, so the last
        // run's failures are not this one's (review finding 9). No pass plans
        // a failed pick again, so those Retry can help stay until it.
        let signedIn = Set(model.accounts.map(\.id))
        picks.keep(accounts: signedIn)
        picks.runStarted()
        failures = failures.filter {
            signedIn.contains($0.value.account) && (!takesAlbums || ($0.value.picked && $0.value.retryable))
        }
        if takesAlbums { albumsAfter.removeAll { $0.destination == destination } }
        pickedSinceStart = false
        retryNeedsAlbums = false
        status.failedCount = failures.count
        status.phase = .running
        status.lastError = nil
        observer?.runStarted(personStarted: overridingConditions)
        task = Task { [weak self] in
            guard let self else { return }
            await self.run()
            self.finishRun()
        }
    }

    // MARK: - The run

    private func run() async {
        announced = false
        announcedHolds = [:]
        limitedNoted = false
        unstartedReason = nil
        lanes = []
        timer = RunTimer()
        uplink = UplinkMeter()
        loggedTiming = timer.totals()
        // A paused run of picks can be resumed with nothing left to send.
        guard takesAlbums || !picks.isEmpty else { return }
        lanes = makeLanes()
        defer { closeWhatsApp() }
        guard !lanes.isEmpty else {
            unstartedReason = "Sign in with Google in Settings to start backing up."
            status.lastError = unstartedReason
            return
        }
        // Only now: a run with no account to send to leaves a backup that is
        // due still due, as on Android.
        if takesAlbums {
            let trigger = trigger, schedule = model.settings.schedule
            model.updateScheduleMarks { $0.started(trigger, at: Date(), schedule: schedule) }
        }
        for lane in lanes { await lane.upload.runStarted() }
        chatsLeft = false
        photoHashes = []
        if model.photosStatus == .limited, !limitedNoted {
            limitedNoted = true
            model.log(.photos, "Photos access is limited to the photos you chose: only those are backed up.")
        }
        let watch = watchUplink()
        defer {
            watch.cancel()
            status.network = nil
            status.bytesPerSecond = nil
        }
        // Passes repeat because one pass can make work for the next: a photo
        // uploaded for All Photos may also belong to a mirrored album.
        var chats = WhatsAppTurn()
        var interrupted = false
        while !shouldHalt, lanes.contains(where: { !$0.halted }) {
            if takesAlbums {
                await model.reloadAlbums()
                // Each pass, as for albums: a chat may be turned on mid-run.
                if chats.includesChats { await openWhatsApp() }
            }
            let working = lanes.filter { !$0.halted }
            let pass = SharedPass(plans: working.map { ($0.account, plan(for: $0, withChats: chats.includesChats)) },
                                  batchSize: Self.batchSize)
            for lane in working {
                let pending = pass.uploads[lane.account] ?? 0
                if interrupted { lane.tally.replanned(pending) } else { lane.tally.planned(pending) }
            }
            interrupted = false
            syncStatus()
            announce()
            if pass.isEmpty {
                if takesAlbums, chats.bringInChats(wanted: model.whatsApp.isWanted) { continue }
                break
            }
            let pausesBefore = pauses
            let progressed = await execute(pass)
            saveAll()
            if shouldHalt { break }
            // Paused and resumed within the pass: what it gave up is planned
            // again rather than read as a pass that could do nothing.
            if pauses != pausesBefore {
                interrupted = true
                continue
            }
            if !progressed, !(takesAlbums && chats.bringInChats(wanted: model.whatsApp.isWanted)) { break }
        }
        await archiveChats()
        await logTiming("run", timer.totals())
    }

    // MARK: - The link

    /// Once a second: the speed changes between the engine's own events.
    private func watchUplink() -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                await self?.readUplink()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func readUplink() async {
        let network = model.conditions.network
        let speed = uplink.bytesPerSecond()
        let changed = status.network != network
        if changed { status.network = network }
        if status.bytesPerSecond != speed { status.bytesPerSecond = speed }
        // A batch already going narrows too: `send` recaps only as it starts,
        // and one begun on Wi-Fi would go on starting files 16 wide on mobile
        // data (review, 2026-12-30).
        guard changed else { return }
        let cap = UplinkRule.uploadCap(for: network)
        for lane in lanes { await lane.upload.recap(cap) }
    }

    // MARK: - Timing

    /// Numbers only, so all of it is public: items, bytes, milliseconds per
    /// part, uploads at once and the kind of network (RunTiming.line).
    private func logTiming(_ kind: StaticString, _ totals: RunTiming.Totals) async {
        var parallel = 0
        for lane in lanes { parallel = max(parallel, await lane.upload.parallelism.current) }
        let line = RunTiming.line(totals, parallel: parallel, accounts: lanes.count, network: model.conditions.network)
        Log.engine.notice("timing \(kind.description, privacy: .public) \(line, privacy: .public)")
    }

    private func logBatchTiming() async {
        let totals = timer.totals()
        let batch = totals.since(loggedTiming)
        loggedTiming = totals
        await logTiming("batch", batch)
    }

    // MARK: - WhatsApp

    private var inBackground: Bool { UIApplication.shared.applicationState != .active }

    private func openWhatsApp() async {
        guard !chatsLeft, model.whatsApp.isWanted else { return }
        // Read again only for a chat turned on since the last read.
        if let chatSource, chatSource.covers(model.whatsApp.state.chatsOn) { return }
        guard WhatsAppReadOutcome.mayRead(shortTurn: BackgroundCoordinator.shared.isShortBackgroundTurn,
                                          ready: model.whatsApp.isReady) else {
            chatsLeft = true
            model.whatsApp.wait()
            model.log(.photos, "WhatsApp was left for later: there was no time to read its folder.")
            return
        }
        status.activity = .readingWhatsApp
        let ready = await model.whatsApp.prepareForRun(background: inBackground)
        status.activity = nil
        let outcome = WhatsAppReadOutcome(ready: ready, stopped: Task.isCancelled || status.phase == .stopping,
                                          wanted: model.whatsApp.isWanted)
        guard outcome == .take, let folder = model.whatsApp.folder else {
            if outcome == .unreadable {
                chatsLeft = true
                model.log(.photos, "WhatsApp was left for later: its folder could not be read.")
            }
            return
        }
        model.whatsApp.taken()
        closeWhatsApp()
        chatSource = model.whatsApp.source
        if folder.startAccessingSecurityScopedResource() { chatFolder = folder }
    }

    private func closeWhatsApp() {
        chatFolder?.stopAccessingSecurityScopedResource()
        chatFolder = nil
        chatSource = nil
        chatCache = nil
    }

    /// The chat albums as the switches stand now: one turned off takes
    /// nothing more.
    private var chatAlbums: [AlbumSnapshot] {
        guard let chatSource else { return [] }
        let on = model.whatsApp.state.chatsOn
        if let chatCache, chatCache.on == on { return chatCache.albums }
        let albums = chatSource.albums(on: on)
        chatCache = (on, albums)
        return albums
    }

    private func isTurnedOff(_ albumID: String) -> Bool {
        WhatsAppBackup.chatKey(of: albumID).map { !model.whatsApp.state.isOn($0) } ?? false
    }

    /// One account's steps for the chats, after its Photos albums.
    private func planChats(for lane: EngineLane, done: Set<String>) -> [PlannedStep] {
        let chats = chatAlbums
        guard !chats.isEmpty else { return [] }
        noteRebaselined(change(lane) { WhatsAppBackup.rebaseline(&$0, albums: chats) } ?? [], lane: lane)
        let steps = WhatsAppBackup.plan(albums: chats, state: record(lane), batchSize: Self.batchSize, excludingAssets: done,
                                        excludingAlbums: lane.failedAlbums, albumAddsThisRun: lane.albumAddsThisRun)
        keepHeld(WhatsAppBackup.heldAdds(albums: chats, state: record(lane), albumAddsThisRun: lane.albumAddsThisRun), lane: lane)
        return steps
    }

    /// Chat files are sent where they are, after a second look: nothing is
    /// copied and nothing in the folder is written.
    private func stageChats(_ ids: [String], into batch: inout StagedBatch) async {
        for id in ids {
            if Task.isCancelled || status.phase == .stopping { return }
            // Turned off or forgotten since the pass was planned: not even read.
            guard let item = chatSource?.item(id), item.chatKeys.contains(where: model.whatsApp.state.isOn) else { continue }
            timer.begin(.hash)
            let (check, hash) = await Task.detached(priority: .utility) { () -> (WhatsAppMediaItem.FileCheck, Data?) in
                let check = item.check()
                return (check, check == .ready ? try? ContentHash.sha1(of: item.url) : nil)
            }.value
            timer.end(.hash)
            if let hash {
                batch.items[id] = StagedItem(assetID: id, file: item.url, fileName: item.url.lastPathComponent, sha1: hash,
                                             timestamp: item.timestamp, size: item.bytes)
            } else if check == .gone {
                batch.failures[id] = "WhatsApp no longer has this file."
            } else if check == .changed {
                batch.failures[id] = "This WhatsApp file changed; the next backup reads it again."
            } else if inBackground {
                // Locked, most likely: not sent and not failed.
                model.whatsApp.wait()
                return
            } else {
                batch.failures[id] = "This WhatsApp file could not be read."
            }
        }
    }

    var failedItems: Set<String> {
        _ = status.failedCount
        return Set(failures.values.map(\.assetID))
    }

    private func makeLanes() -> [EngineLane] {
        let accounts: [BackupAccount] = if !takesAlbums {
            model.runnableAccounts.filter { picks.accounts.contains($0.id) }
        } else {
            switch destination {
            case .chosen: model.targetAccounts
            case let .only(id): model.runnableAccounts.filter { $0.id == id }
            }
        }
        let quality = model.settings.quality
        return accounts.compactMap { account in
            let record = RunRecord(kind: .photos, trigger: trigger, conditions: model.conditions.summary)
            guard let authData = usableCredential(for: account.id),
                  let credential = try? GooglePhotosCredential(authData: authData) else {
                model.log(.account, "\(account.title) has no usable sign-in on this device; sign in again in Settings.", problem: true)
                return nil
            }
            let client = TimedUploader(makeClient(credential), timer: timer, meter: uplink)
            let upload = UploadLane(account: account.id, client: client, quality: quality,
                                    parallelism: UploadParallelism(cap: UplinkRule.uploadCap(for: model.conditions.network),
                                                                   automatic: true))
            return EngineLane(account: account.id, title: account.title, upload: upload, client: client,
                              isPrimary: account.id == model.primaryAccount?.id, record: record)
        }
    }

    func backlogSizes() -> [Int64] {
        let albums = model.albums.map(\.snapshot), settings = model.settings, selection = model.state.selectedAlbumIDs
        var wanted: [[String]] = []
        for account in model.targetAccounts {
            var ids = Set<String>()
            var state = model.record(of: account.id) ?? BackupState()
            state.selectedAlbumIDs = selection
            let steps = BackupPlanner.plan(picked: picks.plan(for: account.id, excluding: []), state: state, batchSize: Self.batchSize)
                + BackupPlanner.plan(albums: albums, state: state, mirrorAlbums: settings.mirrorAlbums, batchSize: Self.batchSize,
                                     reuploadEdits: settings.reuploadEdits, uploadsHidden: account.id == model.primaryAccount?.id)
                + WhatsAppBackup.plan(albums: model.whatsApp.albums, state: state, batchSize: Self.batchSize, excludingAssets: [],
                                      excludingAlbums: [], albumAddsThisRun: [:])
            for step in steps {
                switch step {
                case let .upload(_, _, assets), let .reupload(assets): ids.formUnion(assets)
                case .addToAlbum: break
                }
            }
            wanted.append(Array(ids))
        }
        let all = Set(wanted.flatMap { $0 })
        // Too many to fit whatever their sizes: not worth asking Photos.
        guard all.count <= ShortWindow.itemLimit else { return Array(repeating: 0, count: all.count) }
        var sizes = AssetExporter.likelySizes(of: all.filter { !WhatsAppBackup.isItem($0) }, picked: pickedFiles)
        for id in all where WhatsAppBackup.isItem(id) { sizes[id] = model.whatsApp.source.item(id)?.bytes }
        return ShortWindow.cost(wanted, sizes: sizes)
    }

    private func usableCredential(for account: String) -> String? {
        #if DEBUG
        if E2EHooks.value("PHOTOS_BACKUP_E2E_NO_CREDENTIAL") == "1" { return nil }
        #endif
        return model.credential(for: account)
    }

    /// One account's pass, as the Mac plans it: its picks first, then the
    /// selected albums when the run takes them. What this run already
    /// confirmed is never planned again in it.
    private func plan(for lane: EngineLane, withChats: Bool) -> [PlannedStep] {
        let settings = model.settings
        let done = lane.failedAssets.union(lane.tally.confirmedIDs)
        let picked = BackupPlanner.plan(picked: picks.plan(for: lane.account, excluding: done), state: record(lane),
                                        batchSize: Self.batchSize)
        guard takesAlbums else { return picked }
        let albums = model.albums.map(\.snapshot)
        if settings.mirrorAlbums { rebaselineUnknownMirrors(in: albums + model.unlistedAlbums, lane: lane) }
        if settings.reuploadEdits { stampEarlierUploads(in: albums, lane: lane) }
        let steps = BackupPlanner.plan(albums: albums, state: record(lane), mirrorAlbums: settings.mirrorAlbums,
                                       batchSize: Self.batchSize, excludingAssets: done.union(picks.ids(for: lane.account)),
                                       excludingAlbums: lane.failedAlbums, reuploadEdits: settings.reuploadEdits,
                                       uploadsHidden: lane.isPrimary, albumAddsThisRun: lane.albumAddsThisRun)
        if settings.mirrorAlbums {
            keepHeld(BackupPlanner.heldAlbumAdds(albums: albums, state: record(lane), albumAddsThisRun: lane.albumAddsThisRun),
                     lane: lane)
        }
        return picked + steps + (withChats ? planChats(for: lane, done: done) : [])
    }

    /// Every batch of the pass, prepared ahead of the uploads, then each
    /// account's own album adds and edits.
    private func execute(_ pass: SharedPass) async -> Bool {
        var progressed = false
        let sending = lanes.filter { lane in !lane.halted && pass.batches.contains { $0.accounts.contains(lane.account) } }
        if !sending.isEmpty {
            let feed = StagedFeed(accounts: Set(sending.map(\.account)))
            // Stop, pause or an early end: nothing staged stays behind.
            defer { feed.clear() }
            async let prepared: Void = prepare(pass.batches, into: feed)
            let results = await sideBySide(sending) { lane in await self.upload(from: feed, lane: lane) }
            await prepared
            progressed = results.contains(true)
            saveAll()
            if lowOnSpace { stopForSpace() }
        }
        guard !shouldHalt else { return progressed }
        let rest = lanes.filter { !$0.halted && !(pass.rest[$0.account] ?? []).isEmpty }
        let results = await sideBySide(rest) { lane in
            var moved = false
            for step in pass.rest[lane.account] ?? [] where !lane.halted && !self.shouldHalt {
                moved = await self.execute(step, lane: lane) || moved
            }
            return moved
        }
        return progressed || results.contains(true)
    }

    /// Exports and hashes batch after batch while the uploads go, as far
    /// ahead as StagedWindow allows. A batch that reaches the limit is handed
    /// over in parts.
    private func prepare(_ batches: [SharedPass.Batch], into feed: StagedFeed) async {
        defer { feed.closed = true }
        for batch in batches {
            var left = batch.assetIDs
            while !left.isEmpty {
                let wanted = Set(batch.accounts.filter { feed.accounts.contains($0) && lane(for: $0)?.halted == false })
                if wanted.isEmpty { break }
                // With every account's part over there is nothing to wait
                // for Wi-Fi or a charger for: the run ends and says why.
                guard await waitForRoom(feed),
                      await waitUntilClear(retryAt: nil, waiter: Self.exportWaiter, abandoned: { feed.accounts.isEmpty })
                else { return }
                let (staged, rest) = await stage(left, includingHidden: batch.includingHidden, held: { feed.window })
                if shouldHalt { return staged.remove() }
                if rest.count < left.count {
                    feed.publish(batch, staged: staged, for: wanted)
                } else {
                    staged.remove()
                    // Nothing fitted beside what is held: wait for some to go.
                    guard await waitForFiles(toGoFrom: feed) else { return }
                }
                left = rest
                if lowOnSpace { return }
            }
        }
    }

    /// False when nothing more is to be prepared.
    private func waitForRoom(_ feed: StagedFeed) async -> Bool {
        var waiting = false
        defer { if waiting { timer.end(.waitForUploads) } }
        while !feed.accounts.isEmpty {
            // Free space is read only once the counts allow a batch, and then
            // once a second: a read took 86 ms on a busy Mac (2026-12-29).
            let counted = feed.window.mayPrepare(freeSpace: nil)
            if counted, feed.window.mayPrepare(freeSpace: Self.availableSpace()) { break }
            if !waiting { timer.begin(.waitForUploads) }
            waiting = true
            guard await sleepUnlessHalted(counted ? 1 : 0.05) else { return false }
        }
        return !shouldHalt && !feed.accounts.isEmpty
    }

    private func waitForFiles(toGoFrom feed: StagedFeed) async -> Bool {
        let freed = feed.freed
        timer.begin(.waitForUploads)
        defer { timer.end(.waitForUploads) }
        repeat {
            guard await sleepUnlessHalted(0.05) else { return false }
        } while feed.freed == freed && !feed.window.isEmpty
        return true
    }

    private func chunk(_ index: Int, of feed: StagedFeed) async -> StagedChunk? {
        var waiting = false
        defer { if waiting { timer.end(.waitForPreparation) } }
        while index >= feed.chunks.count {
            if feed.closed { return nil }
            if !waiting { timer.begin(.waitForPreparation) }
            waiting = true
            guard await sleepUnlessHalted(0.02) else { return nil }
        }
        return shouldHalt ? nil : feed.chunks[index]
    }

    /// One account's side of the feed. The next send begins once the files of
    /// the one before are up, while that one is committed and filed; no third
    /// begins before the first is done.
    private func upload(from feed: StagedFeed, lane: EngineLane) async -> Bool {
        let progressed = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            var beforeLast: Latch?
            var last: Latch?
            var index = 0
            while !lane.halted, let chunk = await chunk(index, of: feed) {
                index += 1
                guard chunk.accounts.contains(lane.account) else { continue }
                let sends = chunk.batch.sends(for: lane.account)
                failExports(chunk.staged, of: sends.flatMap(\.assetIDs), lane: lane)
                var parts: [Latch] = []
                for send in sends where !lane.halted && !shouldHalt {
                    await beforeLast?.wait()
                    feed.started(chunk)
                    let uploaded = Latch(), done = Latch()
                    group.addTask { @MainActor in
                        let moved = await self.send(send, staged: chunk.staged, lane: lane, uploaded: uploaded)
                        uploaded.open()
                        done.open()
                        return moved
                    }
                    parts.append(done)
                    (beforeLast, last) = (last, done)
                    await uploaded.wait()
                }
                guard parts.count == sends.count else { break }
                group.addTask { @MainActor [parts] in
                    for part in parts { await part.wait() }
                    self.saveAll()
                    if feed.finished(chunk, by: lane.account) { await self.logBatchTiming() }
                    return false
                }
            }
            var progressed = false
            for await moved in group { progressed = progressed || moved }
            return progressed
        }
        // Only now: nothing of this account reads the files any more.
        feed.drop(lane.account)
        return progressed
    }

    /// Review finding 5. A phone below its free-space floor ends the run:
    /// what was not exported stays not sent (never failed), and the next
    /// backup carries on once there is room. The Mac waits for space
    /// another batch will free; a phone has no such batch to wait for.
    private func stopForSpace() {
        let message = "This \(AppEnvironment.deviceName) is almost out of storage, so the backup stopped before exporting more photos; "
            + "it carries on when there is space again."
        status.lastError = message
        model.log(.photos, message, problem: true)
        for lane in lanes where !lane.halted { halt(lane, message) }
    }

    private func execute(_ step: PlannedStep, lane: EngineLane) async -> Bool {
        switch step {
        case let .upload(albumID, title, assetIDs):
            // Another account's picks are looked for with hidden ones too, so
            // that one hidden since it was picked is withheld, not "missing".
            return await stageAndSend(assetIDs, albumID: albumID, title: title,
                                      includingHidden: albumID == BackupPlanner.pickedAlbumID, lane: lane)
        case let .addToAlbum(albumID, title, assetIDs, _):
            guard !lane.failedAlbums.contains(albumID), !isTurnedOff(albumID) else { return false }
            return await addToAlbum(assetIDs, albumID: albumID, title: title, lane: lane)
        case let .reupload(assetIDs):
            let changed = await checkEdits(assetIDs, lane: lane)
            guard !changed.isEmpty else { return false }
            lane.tally.planned(changed.count)
            syncStatus()
            return await stageAndSend(changed, albumID: "edits", title: nil, includingHidden: false, lane: lane)
        }
    }

    private func stageAndSend(_ assetIDs: [String], albumID: String, title: String?, includingHidden: Bool,
                              lane: EngineLane) async -> Bool {
        var left = assetIDs
        var progressed = false
        while !left.isEmpty, !shouldHalt, !lane.halted {
            let (staged, rest) = await stage(left, includingHidden: includingHidden, held: { StagedWindow() })
            defer { staged.remove() }
            let part = Array(left.dropLast(rest.count))
            if part.isEmpty, rest.count == left.count { break }
            failExports(staged, of: part, lane: lane)
            let share = SharedPass.Send(account: lane.account, albumID: albumID, albumTitle: title, assetIDs: part)
            progressed = await send(share, staged: staged, lane: lane) || progressed
            left = rest
            if lowOnSpace { break }
        }
        return progressed
    }

    private func sideBySide(_ lanes: [EngineLane], _ part: @escaping @MainActor (EngineLane) async -> Bool) async -> [Bool] {
        await withTaskGroup(of: Bool.self) { group in
            for lane in lanes { group.addTask { @MainActor in await part(lane) } }
            var results: [Bool] = []
            for await result in group { results.append(result) }
            return results
        }
    }

    // MARK: - Sending

    /// One account's share of a batch: its uploads, then its album step for
    /// what they committed (the bridge's upload request with an album).
    private func send(_ send: SharedPass.Send, staged: StagedBatch, lane: EngineLane, uploaded: Latch? = nil) async -> Bool {
        guard !isTurnedOff(send.albumID) else { return false }
        let state = record(lane)
        if !lane.isPrimary { withhold(staged.primaryOnly.intersection(send.assetIDs), from: lane) }
        let items = send.assetIDs.filter { lane.isPrimary || !staged.primaryOnly.contains($0) }.compactMap { staged.items[$0] }
            .filter { !lane.failedAssets.contains($0.assetID) }
            .map { $0.forced(state.forcedUploads?.contains($0.assetID) == true) }
        guard !items.isEmpty else { return false }
        photoHashes.formUnion(items.lazy.filter { !WhatsAppBackup.isItem($0.assetID) }.map(\.sha1))
        // The network may have changed since the last send.
        await lane.upload.recap(UplinkRule.uploadCap(for: model.conditions.network))
        let sent = Committed()
        let stamps = staged.stamps
        let end = await lane.upload.send(items, wait: { [weak self] until in
            await self?.waitUntilClear(retryAt: until, waiter: lane.account) ?? false
        }, report: { [weak self] id, outcome in
            let item = items.first { $0.assetID == id }
            await self?.recordOutcome(id, outcome, lane: lane, stamp: stamps[id], size: item?.size ?? 0, sha1: item?.sha1,
                                      into: sent)
        }, uploadsDone: { await uploaded?.open() })
        let committed = sent.ids
        save(lane)
        switch end {
        case let .halted(reason):
            halt(lane, Self.describe(reason))
            model.log(reason.kind == .auth ? .account : .network, Self.describe(reason), problem: true)
        case .stopped, .finished:
            break
        }
        var progressed = !committed.isEmpty
        // "Mirror albums" is about Photos albums; the switches choose chats.
        if case .finished = end, let title = send.albumTitle,
           model.settings.mirrorAlbums || WhatsAppBackup.isChatAlbum(send.albumID), !lane.failedAlbums.contains(send.albumID),
           !committed.isEmpty {
            progressed = await albumStep(committed, albumID: send.albumID, title: title, lane: lane) || progressed
        }
        let exhausted = items.filter { failures[Self.row(lane.account, $0.assetID)]?.retryable == true }
        if !exhausted.isEmpty {
            model.log(.photos, "\(exhausted.count) item\(exhausted.count == 1 ? "" : "s") failed after "
                      + "\(RetryPolicy().maxAttempts) attempts; Activity shows what Google said.", problem: true)
        }
        return progressed
    }

    private func withhold(_ assetIDs: Set<String>, from lane: EngineLane) {
        let queued = assetIDs.filter { picks.contains($0, for: lane.account) }
        guard !queued.isEmpty else { return }
        picks.drop(for: lane.account) { queued.contains($0) }
        model.log(.photos, "\(Self.photos(queued.count)) not sent\(to(lane)): hidden photos go to the first account only.")
    }

    private func recordOutcome(_ id: String, _ outcome: ItemOutcome, lane: EngineLane, stamp: EditStamp?, size: Int64,
                               sha1: Data?, into sent: Committed) {
        let row = Self.row(lane.account, id)
        switch outcome {
        case let .committed(mediaKey, existing):
            change(lane) { $0.recordUpload(assetID: id, mediaKey: mediaKey, existing: existing, stamp: stamp, sha1: sha1) }
            lane.tally.confirmed(id, existing: existing, bytes: size)
            timer.sent(items: 1, bytes: existing ? 0 : size)
            sent.ids.append(id)
            lane.failedAssets.remove(id)
            failures[row] = nil
            if lane.isPrimary, let file = pickedFiles.removeValue(forKey: id) { PickedFile.discard(file) }
            dirty.insert(lane.account)
            saveIfDue()
        case let .failed(message, retryable):
            lane.tally.failed(id)
            lane.failedAssets.insert(id)
            failures[row] = Failure(account: lane.account, assetID: id, message: message, retryable: retryable,
                                    picked: picks.contains(id, for: lane.account))
        case .notSent:
            break
        }
        syncStatus()
    }

    // MARK: - Albums

    /// Adds the photos `assetIDs` stand for to the album, creating it when it
    /// has no Google album yet. True when anything went in or was found gone.
    private func albumStep(_ assetIDs: [String], albumID: String, title: String, lane: EngineLane) async -> Bool {
        await lane.filing.take()
        defer { lane.filing.give() }
        // Another batch of this account may have been refused meanwhile.
        if let hold = await lane.upload.hold(at: Date()) {
            guard await waitUntilClear(retryAt: hold, waiter: lane.account) else { return false }
        }
        // The step before may have ended the account's part or lost the album.
        guard !lane.halted, !lane.failedAlbums.contains(albumID) else { return false }
        let state = record(lane)
        let filed = state.mirrors[albumID]?.addedAssetIDs ?? []
        let pending = assetIDs.filter { state.uploaded[$0] != nil && !filed.contains($0) }
        guard !pending.isEmpty else { return false }
        let keys = pending.compactMap { state.uploaded[$0]?.mediaKey }
        let isChat = WhatsAppBackup.isChatAlbum(albumID)
        let result = await AlbumMirroring.add(keys, to: state.mirrors[albumID]?.googleAlbumID, named: title, using: lane.client,
                                              retriesCreate: !isChat,
                                              sleep: { [weak self] seconds in await self?.sleepUnlessHalted(seconds) ?? false })
        // Without the switch: one turned off while its first batch was sending
        // must not leave the rest of the chat held once it is on again.
        let members = isChat ? chatSource?.albums(on: Set([WhatsAppBackup.chatKey(of: albumID)].compactMap { $0 }))
            .first?.assetIDs ?? []
            : model.albums.first { $0.id == albumID }?.snapshot.visibleAssetIDs ?? []
        let applied = change(lane) { AlbumMirroring.apply(result, albumID: albumID, assetIDs: pending, members: members, to: &$0) }
            ?? AlbumMirroring.Applied()
        if applied.counted > 0 { lane.albumAddsThisRun[albumID, default: 0] += applied.counted }
        logForgotten(applied.forgotten, lane: lane)
        save(lane)
        // A stop or iOS's expiry cancels the call in flight, which reads as
        // a network failure: not a halt, a problem line or a notification
        // (review finding 7).
        if result.stopped || shouldHalt { return !result.added.isEmpty || !applied.forgotten.isEmpty }
        if let error = result.error {
            switch error {
            case .rateLimited:
                // What went in is recorded; the rest goes again once the hold
                // is over, planned as an album add on the next pass.
                if await lane.upload.hitRateLimit() {
                    halt(lane, UploadLane.rateLimitGiveUp)
                    model.log(.network, UploadLane.rateLimitGiveUp, problem: true)
                }
            case .auth, .invalidCredential, .storageFull, .network:
                let reason = LaneHalt(kind: Self.haltKind(error), message: error.message)
                halt(lane, Self.describe(reason))
                model.log(reason.kind == .auth ? .account : .network, Self.describe(reason), problem: true)
            default:
                lane.failedAlbums.insert(albumID)
                // Google's words could echo the album's name, a chat's.
                status.lastError = "Backed up, but not added to a Google Photos album" + (isChat ? "." : ": \(error.message)")
                logAlbumRefused(albumID, title, error.message, lane: lane)
            }
        }
        return !result.added.isEmpty || !applied.forgotten.isEmpty
    }

    /// An album add the planner made on its own (photos Google already has):
    /// tried again after Google's hold, as the Mac's addToAlbum loop does.
    private func addToAlbum(_ assetIDs: [String], albumID: String, title: String, lane: EngineLane) async -> Bool {
        var progressed = false
        while !shouldHalt, !lane.halted, !lane.failedAlbums.contains(albumID) {
            guard await waitUntilClear(retryAt: await lane.upload.hold(at: Date()), waiter: lane.account) else { break }
            let moved = await albumStep(assetIDs, albumID: albumID, title: title, lane: lane)
            progressed = progressed || moved
            let state = record(lane)
            let filed = state.mirrors[albumID]?.addedAssetIDs ?? []
            let left = assetIDs.filter { state.uploaded[$0] != nil && !filed.contains($0) }
            if left.isEmpty || !moved, await lane.upload.hold(at: Date()) == nil { break }
        }
        return progressed
    }

    /// Last, once everything that could be filed is: chat items in their
    /// albums leave the main view, also ones filed by an earlier run. Nothing
    /// here fails the run.
    private func archiveChats() async {
        guard takesAlbums, model.whatsApp.archivesNow, let chatSource else { return }
        let host = WhatsAppArchiveHost(
            isOn: { self.model.whatsApp.archivesNow },
            isHalting: { self.shouldHalt },
            isHeld: { account in
                guard let lane = self.lane(for: account), self.holdingCondition() == nil else { return true }
                return await lane.upload.hold(at: Date()) != nil
            },
            chatsOn: { self.model.whatsApp.state.chatsOn },
            record: { self.lane(for: $0).map(self.record) ?? BackupState() },
            keep: { account, body in
                guard let lane = self.lane(for: account) else { return }
                self.change(lane, body)
                self.save(lane)
            },
            archive: { account, keys throws(GooglePhotosError) in
                try await self.lane(for: account)?.client.archive(dedupKeys: keys)
            })
        status.activity = .archiving
        defer { status.activity = nil }
        let outcome = await WhatsAppArchive.run(accounts: lanes.filter { !$0.halted }.map(\.account),
                                                source: chatSource, photos: photoHashes, host: host)
        if outcome.archived > 0 { model.log(.photos, "WhatsApp items archived in Google Photos: \(outcome.archived).") }
        if outcome.unarchivable > 0 {
            model.log(.photos, "WhatsApp items that cannot be archived, their files being gone: \(outcome.unarchivable).")
        }
        if outcome.refused > 0 {
            model.log(.photos, "WhatsApp items Google would not archive, asked again in a week: \(outcome.refused).")
        }
        if outcome.failed > 0, !shouldHalt {
            model.log(.photos, "WhatsApp items not archived, to be tried by the next backup: \(outcome.failed).")
        }
    }

    private func logForgotten(_ forgotten: [String], lane: EngineLane) {
        guard !forgotten.isEmpty else { return }
        let later = forgotten.filter { lane.tally.confirmedIDs.contains($0) }.count
        let now = forgotten.count - later
        var parts: [String] = []
        if now > 0 { parts.append("\(now) uploading again now") }
        if later > 0 { parts.append("\(later) on the next backup") }
        model.log(.photos, "Google Photos no longer had \(forgotten.count) backed-up \(forgotten.count == 1 ? "photo" : "photos")\(to(lane)): "
                  + parts.joined(separator: ", ") + ".")
    }

    private func logAlbumRefused(_ albumID: String, _ title: String, _ message: String, lane: EngineLane) {
        if WhatsAppBackup.isChatAlbum(albumID), record(lane).mirrors[albumID]?.googleAlbumID == nil {
            model.log(.photos, "Google Photos did not answer with an album for a WhatsApp chat\(to(lane)). Its items are backed up; "
                      + "the next backup asks for the album again.", problem: true)
            return
        }
        let said = WhatsAppBackup.isChatAlbum(albumID) ? "" : " (\(message))"
        model.log(.photos, "Google Photos refused to add photos to an album\(said). Its Google album may have been "
                  + "deleted; nothing was sent again, and the next backup tries once more.", problem: true)
        model.log(.photos, "The album Google Photos refused is \(WhatsAppBackup.spokenTitle(albumID: albumID, title: title))\(to(lane)).")
    }

    private func rebaselineUnknownMirrors(in albums: [AlbumSnapshot], lane: EngineLane) {
        noteRebaselined(change(lane) { $0.rebaselineUnknownMirrors(in: albums) } ?? [], lane: lane)
    }

    private func noteRebaselined(_ rebaselined: [RebaselinedAlbum], lane: EngineLane) {
        guard !rebaselined.isEmpty else { return }
        save(lane)
        for album in rebaselined {
            let photos = Self.photos(album.count)
            model.log(.photos, "A Google album had no record of what it holds, so nothing was added to it: its \(photos) are "
                      + "taken as already there, and only photos added to the album from now on go in.", problem: true)
            let name = WhatsAppBackup.spokenTitle(albumID: album.albumID, title: album.title)
            model.log(.photos, "The album taken as already holding its \(photos) is \(name)\(to(lane)).")
        }
    }

    private func keepHeld(_ held: [HeldAlbumAdds], lane: EngineLane) {
        let grown = held.filter { album in change(lane) { $0.holdAlbumAdds(album.albumID, assetIDs: album.assetIDs) } ?? false }
        if !grown.isEmpty { save(lane) }
        for album in grown where lane.heldAlbumsLogged.insert(album.albumID).inserted {
            let photos = Self.photos(album.assetIDs.count)
            model.logHeldAlbumAdds("\(photos) waiting to be added to an album: more than \(BackupPlanner.linkedAlbumAddLimit) would have "
                                   + "gone into a Google album that already exists, so none were sent. Add them or skip them on the Overview.")
            let name = WhatsAppBackup.spokenTitle(albumID: album.albumID, title: album.title)
            model.log(.photos, "Waiting for Add Them or Skip: \(photos) for \(name)\(to(lane)).")
        }
    }

    // MARK: - Edits

    private func stampEarlierUploads(in albums: [AlbumSnapshot], lane: EngineLane) {
        let unstamped = BackupPlanner.unstampedAssets(albums: albums, state: record(lane))
        guard !unstamped.isEmpty else { return }
        change(lane) { state in
            for (id, date) in unstamped { state.refreshStamp(assetID: id, EditStamp(modified: date, edited: nil)) }
        }
        save(lane)
    }

    /// The changed assets that need uploading; a change that left Google's
    /// copy right (a favourite, a keyword) only refreshes the stamp.
    private func checkEdits(_ assetIDs: [String], lane: EngineLane) async -> [String] {
        let states = await AssetExporter.editStates(of: assetIDs)
        var changed: [String] = []
        for id in assetIDs {
            guard let state = states[id], let modified = state.modified else {
                changed.append(id)
                continue
            }
            let was = record(lane).uploaded[id]?.editStamp
            switch BackupPlanner.editAction(was: was, isEdited: state.edited, editIdentity: state.identity) {
            case .refreshStamp:
                change(lane) { $0.refreshStamp(assetID: id, EditStamp(modified: modified, edited: state.edited, editIdentity: state.identity)) }
            case .upload:
                changed.append(id)
            }
        }
        save(lane)
        if !changed.isEmpty { model.log(.photos, "\(changed.count) edited photo\(changed.count == 1 ? "" : "s") to back up again") }
        return changed
    }

    // MARK: - Export

    /// Exports the front of `assetIDs` into a private folder, a few at a time
    /// and each hashed as soon as it is written, for as long as `held` leaves
    /// room; the second value is what is left for the next time. What is not
    /// exported is not sent and never counted failed.
    private func stage(_ assetIDs: [String], includingHidden: Bool,
                       held: @escaping @MainActor () -> StagedWindow) async -> (StagedBatch, [String]) {
        let directory = StagingArea.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var batch = StagedBatch(directory: directory)
        let chatIDs = assetIDs.filter(WhatsAppBackup.isItem)
        if !chatIDs.isEmpty {
            status.currentFilename = nil
            await stageChats(chatIDs, into: &batch)
        }
        let photoIDs = assetIDs.filter { !WhatsAppBackup.isItem($0) }
        guard !photoIDs.isEmpty else { return (batch, []) }
        let picked = includingHidden ? pickedFiles : [:]
        let sizes = AssetExporter.likelySizes(of: photoIDs, picked: picked)
        var bytes: Int64 = 0
        let taken = await AssetExporter().export(
            photoIDs, includingHidden: includingHidden, pickedFiles: picked, into: directory, timer: timer,
            mayStart: { id, exporting in
                guard !Task.isCancelled, !shouldHalt else { return false }
                let inFlight = exporting.reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) }
                switch held().mayExport(building: bytes, inFlight: inFlight, next: sizes[id], freeSpace: Self.availableSpace()) {
                case .go:
                    return true
                case .enough:
                    return false
                case .outOfSpace:
                    lowOnSpace = true
                    return false
                }
            },
            started: { [weak self] _, name in self?.status.currentFilename = name },
            written: { bytes += $0 },
            finished: { id, result in
                switch result {
                case let .success(asset):
                    guard let hash = asset.sha1 else {
                        batch.failures[asset.assetID] = "The exported file could not be read."
                        return
                    }
                    if asset.primaryOnly { batch.primaryOnly.insert(asset.assetID) }
                    batch.items[asset.assetID] = StagedItem(assetID: asset.assetID, file: asset.url, fileName: asset.filename,
                                                            sha1: hash, timestamp: asset.created ?? Date(), size: asset.size)
                    if let stamp = asset.stamp { batch.stamps[asset.assetID] = stamp }
                    batch.bytes += asset.size
                case let .failure(error):
                    batch.failures[id] = error.localizedDescription
                }
            })
        return (batch, Array(photoIDs.dropFirst(taken)))
    }

    /// A photo Photos would not hand over fails for each account that wanted
    /// it, and for no other: a hidden pick is the primary's alone.
    private func failExports(_ staged: StagedBatch, of assetIDs: [String], lane: EngineLane) {
        var failed = false
        for id in assetIDs where !lane.failedAssets.contains(id) {
            guard let message = staged.failures[id] else { continue }
            lane.tally.failed(id)
            lane.failedAssets.insert(id)
            failures[Self.row(lane.account, id)] = Failure(account: lane.account, assetID: id, message: message, retryable: true,
                                                           picked: picks.contains(id, for: lane.account))
            failed = true
        }
        if failed { syncStatus() }
    }

    /// What the planner is told is free.
    static func availableSpace() -> Int64? {
        #if DEBUG
        // Lets a simulator run prove the floor without filling the disk.
        if E2EHooks.value("PHOTOS_BACKUP_E2E_LOW_SPACE") == "1" { return 0 }
        #endif
        return freeSpace()
    }

    static func belowFreeSpaceFloor() -> Bool {
        (availableSpace() ?? .max) < StagedWindow.freeSpaceFloor
    }

    static func freeSpace() -> Int64? {
        let values = try? StagingArea.root.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    // MARK: - Waiting

    /// Holds before the next round while a condition, Google's hold or a
    /// retry's backoff says so; false when the run should not go on (stop,
    /// pause, or no network for two minutes in a run someone started).
    private func waitUntilClear(retryAt: Date?, waiter: String, abandoned: () -> Bool = { false }) async -> Bool {
        defer { endWait(for: waiter) }
        var offlineSince: Date?
        while !shouldHalt {
            // The account's other batch may have ended its part.
            if lane(for: waiter)?.halted == true || abandoned() { return false }
            let now = Date()
            let reason: WaitReason
            if let condition = holdingCondition() {
                reason = condition
                if reason == .offline {
                    let since = offlineSince ?? now
                    offlineSince = since
                    if ConditionsEvaluator.givesUpWaiting(for: reason, startedByPerson: overridesConditions, since: since, now: now) {
                        let message = "No network connection, so this backup stopped; it starts again when you ask or automatically later."
                        status.lastError = message
                        model.log(.network, message, problem: true)
                        for lane in lanes { halt(lane, message) }
                        return false
                    }
                } else {
                    offlineSince = nil
                }
            } else if let retryAt, retryAt > now {
                let held = await lane(for: waiter)?.upload.hold(at: now)
                if let held, let lane = lane(for: waiter), announcedHolds[waiter] != held {
                    // The Mac engine's line when Google's hold starts or grows.
                    announcedHolds[waiter] = held
                    let seconds = Int(held.timeIntervalSince(now).rounded())
                    model.log(.network, "\(EventPhrase.rateLimited); uploads wait \(seconds) s and then carry on\(to(lane)).")
                }
                reason = held.map { .rateLimited(until: $0) } ?? .retrying(until: retryAt)
            } else {
                return true
            }
            enterWait(reason, for: waiter)
            let remaining = reason.until.map { $0.timeIntervalSince(now) } ?? 1
            guard await sleepUnlessHalted(min(1, max(0.05, remaining))) else { return false }
        }
        return false
    }

    /// Only having no network at all holds a run someone started; the "When
    /// to back up" switches hold automatic runs. A change mid-run holds the
    /// next round and clears by itself.
    private func holdingCondition() -> WaitReason? {
        guard let reason = model.conditions.blocking(for: model.settings, startedByPerson: overridesConditions) else { return nil }
        return overridesConditions && reason != .offline ? nil : reason
    }

    private func sleepUnlessHalted(_ seconds: TimeInterval) async -> Bool {
        do {
            try await Task.sleep(for: .seconds(seconds))
        } catch {
            return false
        }
        return !shouldHalt
    }

    private func enterWait(_ reason: WaitReason, for waiter: String) {
        guard waits[waiter] != reason else { return }
        waits[waiter] = reason
        showWaits()
    }

    private func endWait(for waiter: String) {
        guard waits.removeValue(forKey: waiter) != nil else { return }
        showWaits()
    }

    /// The run waits once everything sending waits; one account backing off
    /// while another uploads is still a running backup.
    private func showWaits() {
        let busy = max(1, lanes.filter { !$0.halted }.count)
        let shown: WaitReason? = waits.count >= busy || waits[Self.exportWaiter] != nil ? Self.leading(waits.values) : nil
        if let shown {
            if status.phase == .running || status.phase.isWaiting {
                if status.waitReason != shown, shown.until == nil, status.waitReason?.until != nil || status.waitReason == nil {
                    model.log(.network, "Uploads held: \(shown.title.lowercased())")
                }
                status.phase = .waiting(shown)
            }
        } else if status.phase.isWaiting {
            status.phase = .running
        }
        syncStatus()
    }

    private static func leading(_ reasons: some Collection<WaitReason>) -> WaitReason? {
        if let condition = reasons.first(where: { $0.until == nil }) { return condition }
        if let hold = reasons.first(where: { if case .rateLimited = $0 { true } else { false } }) { return hold }
        return reasons.min { ($0.until ?? .distantPast) < ($1.until ?? .distantPast) }
    }

    // MARK: - Records

    private func lane(for account: String) -> EngineLane? { lanes.first { $0.account == account } }

    private func record(_ lane: EngineLane) -> BackupState {
        model.record(of: lane.account) ?? BackupState()
    }

    @discardableResult
    private func change<T>(_ lane: EngineLane, _ body: (inout BackupState) -> T) -> T? {
        let result = model.modifyRecord(of: lane.account, body)
        dirty.insert(lane.account)
        return result
    }

    private func save(_ lane: EngineLane) {
        model.saveRecord(of: lane.account)
        dirty.remove(lane.account)
        lastSave = Date()
    }

    /// At most about once a second while keys arrive.
    private func saveIfDue() {
        if Date().timeIntervalSince(lastSave) >= 1 { saveAll() }
    }

    private func saveAll() {
        for account in dirty { model.saveRecord(of: account) }
        dirty = []
        lastSave = Date()
    }

    // MARK: - Status and the end of a run

    private func syncStatus() {
        status.runTotal = lanes.reduce(0) { $0 + $1.tally.total }
        status.runDone = lanes.reduce(0) { $0 + $1.tally.done }
        status.accounts = lanes.map { .init(account: $0.account, done: $0.tally.done, total: $0.tally.total) }
        status.failedCount = failures.count
        let reading = takesAlbums && !chatsLeft && model.whatsApp.isWanted
            && chatSource?.covers(model.whatsApp.state.chatsOn) != true
        observer?.runProgressed(done: status.runDone, total: status.runTotal, waiting: status.waitReason, reading: reading)
    }

    private func announce() {
        guard !announced, status.runTotal > 0 else { return }
        announced = true
        let accounts = lanes.count > 1 ? " to \(lanes.count) accounts at the same time" : ""
        model.log(.run, "Started backing up \(status.runTotal) item\(status.runTotal == 1 ? "" : "s")\(accounts) (\(trigger.title))")
    }

    private func halt(_ lane: EngineLane, _ reason: String) {
        lane.halted = true
        lane.lastError = reason
        status.lastError = reason
    }

    private func finishRun() {
        saveAll()
        waits = [:]
        status.currentFilename = nil
        status.activity = nil
        let stopping = status.phase == .stopping
        let paused = status.phase == .pausing || status.phase == .paused
        // A paused run still shows how far each account got.
        if !paused { status.accounts = [] }
        if lanes.isEmpty, let reason = unstartedReason {
            let record = RunRecord(kind: .photos, trigger: trigger, finishedAt: Date(), outcome: .failed(Redactor().redact(reason)),
                                   conditions: model.conditions.summary)
            finished(record, account: nil)
        }
        for lane in lanes {
            var record = lane.record
            record.uploaded = lane.tally.uploaded
            record.existing = lane.tally.existing
            record.failed = lane.tally.failed
            record.bytes = lane.tally.bytes
            record.finishedAt = Date()
            if stopping {
                record.outcome = .stopped
            } else if paused {
                record.outcome = .paused
            } else if lane.halted {
                record.outcome = .failed(Redactor().redact(lane.lastError ?? "The run ended early."))
            } else {
                record.outcome = .completed
            }
            finished(record, account: lane.account)
        }
        // A run iOS cut off is owed: a batch is recorded only once all of it
        // is up, so waiting for the next time could repeat that every day.
        if takesAlbums, !lanes.isEmpty {
            let cutShort = cutShort
            // Not one account's run, nor one that stopped early: what every
            // account was owed has not gone.
            let settled = stopping || (destination == .chosen && !lanes.contains(where: \.halted))
            model.updateScheduleMarks { cutShort ? $0.cutOff(at: Date()) : $0.ended(settled: settled) }
            if !cutShort, settled { model.releaseHold() }
        }
        if expired { model.log(.run, "iOS ended the time it gave the app in the background; the next backup carries on.") }
        // What is backed up, or failed and listed for Retry, is picked no more.
        for lane in lanes {
            let uploaded = record(lane).uploaded
            picks.drop(for: lane.account) { uploaded[$0] != nil || failures[Self.row(lane.account, $0)] != nil }
        }
        discardPickedFiles()
        task = nil
        status.lastRun = Date()
        status.phase = paused && !stopping ? .paused : .idle
        let again = retryRequested
        retryRequested = false
        let next = following(again: again)
        observer?.runEnded(anotherFollows: next != nil)
        next?()
    }

    /// The run to start once this one has ended, if any. After iOS took the
    /// time back, only what the person picked since starts again.
    private func following(again: Bool) -> (() -> Void)? {
        guard status.phase == .idle, !expired || pickedSinceStart else { return nil }
        if again {
            let takes = takesAlbums || retryNeedsAlbums
            return { self.start(self.destination, trigger: .retry, overridingConditions: true, takesAlbums: takes) }
        }
        if !albumsAfter.isEmpty {
            let after = albumsAfter.removeFirst()
            return { self.start(after.destination, trigger: after.trigger, overridingConditions: after.overriding) }
        }
        // Chosen while the run was ending, or for an account it did not go to
        // (the primary, left out of backups). Only for a pick made since the
        // run started: one for an account whose sign-in cannot be read is
        // never planned, and would otherwise restart the engine for ever.
        guard pickedSinceStart, picks.hasUnplanned(among: model.runnableAccounts.map(\.id)) else { return nil }
        return { self.start(self.destination, trigger: .picker, overridingConditions: true, takesAlbums: false) }
    }

    /// Picker files can be hidden photos: one is kept only while its pick
    /// waits or is listed for Retry.
    private func discardPickedFiles() {
        let failed = Set(failures.values.filter { $0.picked && $0.retryable }.map(\.assetID))
        for (id, url) in pickedFiles where !picks.isWaiting(id) && !failed.contains(id) {
            PickedFile.discard(url)
            pickedFiles[id] = nil
        }
    }

    private func finished(_ record: RunRecord, account: String?) {
        let key = account ?? ""
        if !record.isIdle {
            let counts = "\(record.uploaded) uploaded, \(record.existing) already in Google Photos, \(record.failed) failed"
            switch record.outcome {
            case let .failed(reason):
                if reason != lastLoggedFailure[key] { model.log(.run, "\(record.kind.title) run stopped early (\(counts)): \(reason)", problem: true) }
                lastLoggedFailure[key] = reason
            case .stopped: model.log(.run, "\(record.kind.title) run stopped (\(counts))")
            case .paused: model.log(.run, "\(record.kind.title) run paused (\(counts))")
            default:
                model.log(.run, "\(record.kind.title) run finished: \(counts)", problem: record.failed > 0)
                lastLoggedFailure[key] = nil
            }
        }
        model.runFinished(record, account: account)
    }

    // MARK: - Words

    private func to(_ lane: EngineLane) -> String {
        lanes.count > 1 ? " (to \(lane.title))" : ""
    }

    private static func photos(_ count: Int) -> String {
        "\(count.formatted()) photo\(count == 1 ? "" : "s")"
    }

    static func row(_ account: String, _ assetID: String) -> String { "\(account)\u{1F}\(assetID)" }

    private static func haltKind(_ error: GooglePhotosError) -> LaneHalt.Kind {
        switch error {
        case .auth, .invalidCredential: .auth
        case .storageFull: .storageFull
        case .rateLimited: .rateLimit
        default: .network
        }
    }

    /// The Mac's AppModel.describe, for the native client's halts.
    static func describe(_ halt: LaneHalt) -> String {
        switch halt.kind {
        case .auth: "Google refused the account (\(halt.message)). Sign in again in Settings."
        case .network: "Google could not be reached (\(halt.message)). The next run retries."
        case .storageFull: "\(EventPhrase.storageFull) (\(halt.message)). Free up space or change the upload quality."
        case .rateLimit: halt.message
        }
    }
}

extension BackupEngineStatus.Phase {
    var isWaiting: Bool {
        if case .waiting = self { true } else { false }
    }
}
