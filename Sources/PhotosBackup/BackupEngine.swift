import Foundation
import CryptoKit
import Observation
import PhotosBackupCore

struct ActivityItem: Identifiable, Equatable {
    enum Status: Equatable {
        case exporting, hashing, checking
        /// Exported ahead of its batch's turn, waiting for the uploads before it.
        case ready
        case uploading(Double)
        case finalizing, uploaded, existing, stopped
        /// Holding before the next attempt; the text says why.
        case waiting(String)
        case failed(String)

        var isFinished: Bool {
            switch self {
            case .uploaded, .existing, .failed, .stopped: true
            default: false
            }
        }

        var label: String {
            switch self {
            case .exporting: "Preparing from Photos..."
            case .hashing: "Checking..."
            case .checking: "Looking for it in Google Photos..."
            case .ready: "Ready to upload"
            case let .uploading(fraction): "Uploading \(Int(fraction * 100))%"
            case .finalizing: "Finishing..."
            case .uploaded: "Backed up"
            case .existing: "Already backed up"
            case .stopped: "Stopped"
            case let .waiting(reason): reason
            case let .failed(message): message
            }
        }
    }

    /// The row: with several accounts a photo has one per account
    /// (BackupEngine.row), so a failure and its Retry are that account's.
    let id: String
    var filename: String
    var size: Int64?
    var status: Status
    /// Google's own words for a failure, in full, for the detail sheet.
    var detail: String?
    var date = Date()
    /// For a failure: whether trying again may work (the network, a busy
    /// Google) rather than the file itself being the problem.
    var retryable: Bool?
    /// The account the row's upload goes to, for the run view.
    var account: String?

    var isFailed: Bool {
        if case .failed = status { true } else { false }
    }

    /// The photo, Messages item or device item the row is about.
    var assetID: String { BackupEngine.assetID(ofRow: id) }
}

/// Where a failed item came from, so Retry can queue it the same way again.
private enum FailureSource {
    /// A Photos asset in a selected album: the planner finds it again.
    case asset
    case picked
    case messages(MessagesMediaItem)
    case device(DeviceMediaItem)
}

/// What a Messages run files into albums: the conversations that are on, as
/// they were last read.
struct ConversationAlbums {
    /// One album a conversation: its id is MessagesChatBackup.albumID, its
    /// members every item read of it, uploaded or not.
    var albums: [AlbumSnapshot] = []
    /// Those items by id. The archive step reads the file of a record that
    /// kept no SHA-1 (an upload from before 2026-12-31).
    var items: [String: MessagesMediaItem] = [:]
    /// The conversations read whole this time, by chat key. Only for those
    /// does "not among the items" mean the file has left Messages.
    var covered: Set<String> = []

    init() {}

    init(albums: [AlbumSnapshot], items: [MessagesMediaItem], covered: Set<String>? = nil) {
        self.albums = albums
        self.items = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.covered = covered ?? Set(albums.compactMap { MessagesChatBackup.chatKey(of: $0.id) })
    }

    var isEmpty: Bool { albums.isEmpty }
}

/// A failed item and the account whose run it failed in. Retry queues it for
/// that account again: a failure of another account's run once retried on
/// the primary went to the wrong account (PR #53 review).
private struct Failure {
    let source: FailureSource
    let account: String?
}

/// One staged file in a batch, with what to record once Google confirms it.
private struct BatchItem {
    let bridgeItem: BridgeItem
    let size: Int64?
    let stamp: EditStamp?
    /// Present only for connected-device staging. This binds the deletion
    /// decision to the exact bytes Google later reads back.
    let fingerprint: SourceFingerprint?
    /// Messages items only: the SHA-1 of the staged bytes, kept with the
    /// record so the item can be archived once its conversation's album holds it.
    var sha1: Data? = nil

    var id: String { bridgeItem.id }
}

private struct SourceFingerprint: Equatable {
    let sha256: String
    let bytes: Int64
}

/// One upload step's photos, exported into private staging folders (a
/// second one when an export ahead stopped part-way and the rest followed).
/// With several accounts, one export serves every account that planned it,
/// and its folders go once each of them is done (issue #66).
private struct StagedBatch {
    var directories: [URL]
    var ids: [String]
    /// The activity rows (account and asset) the batch holds in flight.
    var rows: [String] = []
    var items: [BatchItem] = []
    /// false when the export stopped before all of `ids` (a hold, the
    /// staging cap, low disk, a stop); the step exports the rest itself.
    var complete = true

    var bytes: Int64 { items.reduce(0) { $0 + ($1.size ?? 0) } }

    mutating func append(_ other: StagedBatch) {
        directories += other.directories
        ids += other.ids
        rows += other.rows
        items += other.items
    }

    func removeFiles() {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
    }
}

/// One batch of a pass that an account has reached (issue #70): exported
/// once, and its files kept until every account in `users` is done with it,
/// so each account walks the pass at its own pace.
@MainActor
private final class SharedSlot {
    /// nil while it exports.
    var staged: StagedBatch?
    var loading: Task<StagedBatch?, Never>?
    /// The accounts still to send from it, or to give it up.
    var users: Set<String>

    init(users: Set<String>) {
        self.users = users
    }
}

/// Runs backups: plans from the selected albums for each account the run
/// goes to, exports each batch from Photos once, uploads it through one
/// bridge per account, all accounts at the same time, and records what
/// Google confirmed in each account's own record.
@MainActor
@Observable
final class BackupEngine {
    enum Phase: Equatable {
        case idle, running, pausing, paused, stopping
        /// Alive but holding before the next batch; `waitReason` says why.
        case waiting
    }

    private(set) var phase: Phase = .idle
    private(set) var activity: [ActivityItem] = []
    /// The accounts of the run in progress, or of the last one, in run order.
    private(set) var lanes: [AccountLane] = []
    #if DEBUG
    @ObservationIgnored private var fixtureTally: RunTally?
    #endif
    /// Items this run set out to upload, and how many have an outcome, over
    /// every account: a photo going to two accounts counts twice.
    var runTotal: Int {
        #if DEBUG
        if let fixtureTally { return fixtureTally.total }
        #endif
        return lanes.reduce(0) { $0 + $1.tally.total }
    }

    var runDone: Int {
        #if DEBUG
        if let fixtureTally { return fixtureTally.done }
        #endif
        return lanes.reduce(0) { $0 + $1.tally.done }
    }

    private(set) var lastError: String?
    private(set) var lastRun: Date?
    /// Set while phase is `.waiting`.
    private(set) var waitReason: WaitReason?
    /// When the current wait began, for the diagnostic report.
    private(set) var waitingSince: Date?
    /// Items that failed for their run, by row, until retried or backed up.
    private var failures: [String: Failure] = [:]

    /// Upload speed and time left in this run, over every account.
    private(set) var meter = ThroughputMeter()

    @ObservationIgnored private unowned let model: AppModel
    /// Upload batches of the current pass exported ahead of their turn, by
    /// batch index. An export let go by a stop or a pass's end finishes its
    /// item in progress on its own; its files go then.
    @ObservationIgnored private let ahead = ExportAhead<StagedBatch>(bytes: \.bytes, isComplete: \.complete,
                                                                     abandoned: { $0.removeFiles() })
    /// What each batch of the current pass exports ahead, by batch index, so
    /// a discard can stop the rows of the one still exporting.
    @ObservationIgnored private var aheadSteps: [Int: (ids: [String], rows: [String])] = [:]
    /// The pass the lanes are walking, and its batches some lane has
    /// reached, by batch index, until every lane is done with each.
    @ObservationIgnored private var walkingPass: SharedPass?
    @ObservationIgnored private var slots: [Int: SharedSlot] = [:]
    /// Every batch index some lane has reached in this pass, let go or not,
    /// so the export ahead never exports one again.
    @ObservationIgnored private var reached = Set<Int>()
    /// The run's first planned work has gone in the timeline.
    @ObservationIgnored private var announced = false
    /// Verification belongs to the run just like upload: Stop terminates it,
    /// and no orphan child can later make a deletion decision.
    @ObservationIgnored private let verifier = BridgeProcess()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var runtime: BridgeRuntime?
    /// Where the next run goes: set by AccountRunner for a pass, and by a
    /// pause for its resume; nil is the active account (see defaultPlans).
    @ObservationIgnored private var nextPlans: [LanePlan]?
    /// Accounts whose failures Retry queued while no run of theirs was going.
    @ObservationIgnored private var retryAccounts: [String] = []
    /// A run that could not start any account: its record, for the history.
    @ObservationIgnored private var unstartedRecord: RunRecord?
    @ObservationIgnored private var picked: [String] = []
    /// Picker files for picks PhotoKit cannot see, until Google has them.
    @ObservationIgnored private var pickedFiles: [String: URL] = [:]
    @ObservationIgnored private var messages: [MessagesMediaItem] = []
    @ObservationIgnored private var deviceItems: [DeviceMediaItem] = []
    /// Kept only while a connected-device run is queued. The device is the
    /// authority for the bytes, never a persistent path on the Mac.
    @ObservationIgnored private weak var deviceSource: ConnectedDeviceSource?
    @ObservationIgnored private var deviceAlbumName: String?
    @ObservationIgnored private var deviceReclaimRequested = false
    @ObservationIgnored private var reclaimGeneration = 0
    @ObservationIgnored private var messagesOnly = false
    /// The conversations the Messages queue is filed into: the primary's
    /// alone, like the queue itself.
    @ObservationIgnored private var conversations = ConversationAlbums()
    /// The albums an add was asked for since the last read: each once, so a
    /// refusal cannot keep the run going.
    @ObservationIgnored private var conversationsTried: Set<String> = []
    /// A Messages read was handed to this run: its end archives what the
    /// conversations' albums hold.
    @ObservationIgnored private var conversationsRead = false
    /// The rows being exported or sent; Retry leaves these alone.
    @ObservationIgnored private var inFlight = Set<String>()
    /// Lives across runs: Google's hold does not end because a run did. One
    /// per account (review of PR #68): a 429 holds that account's uploads
    /// and album calls; the other accounts carry on.
    @ObservationIgnored private var rateLimits = AccountRateLimits()
    /// Back Up Now, picks, Retry and Shortcuts go ahead on a metered network
    /// or battery (RunTrigger.overridesConditions); other runs wait.
    @ObservationIgnored private var overridesConditions = false
    /// Retry asked for items while a run was going; it makes another pass.
    @ObservationIgnored private var retryRequested = false
    @ObservationIgnored private var sleepActivity: NSObjectProtocol?
    /// Per account, the last failure put in the timeline.
    @ObservationIgnored private var lastLoggedFailure: [String: String] = [:]
    @ObservationIgnored private let redactor = Redactor()
    /// What each account sending (or the export, "") waits for, if anything.
    /// The run shows as waiting only once every one of `workers` waits.
    @ObservationIgnored private var waits: [String: WaitReason] = [:]
    @ObservationIgnored private var workers = 1
    #if DEBUG
    /// Tests without a Photos library: files that stand in for the selected
    /// albums, planned and exported per account as an album would be.
    @ObservationIgnored var standInsForTesting: [MessagesMediaItem]?
    /// How many stand-in files were exported: once per photo, however many
    /// accounts it went to.
    @ObservationIgnored private(set) var standInExportsForTesting = 0
    /// The most accounts that had a bridge request in flight at once.
    @ObservationIgnored private(set) var mostAccountsSendingForTesting = 0
    @ObservationIgnored private var accountsSending = 0
    #endif

    private static let activityLimit = 2000
    /// A failure's first line, this long at most, is the row's label; the
    /// whole text is in `detail`.
    private static let labelLimit = 160
    private static let exportWaiter = ""

    init(model: AppModel) {
        self.model = model
    }

    /// One account's row for one item.
    nonisolated static func row(_ account: String, _ assetID: String) -> String { "\(account)\u{1F}\(assetID)" }

    nonisolated static func assetID(ofRow row: String) -> String {
        row.split(separator: "\u{1F}", maxSplits: 1).last.map(String.init) ?? row
    }

    private nonisolated static func account(ofRow row: String) -> String? {
        let parts = row.split(separator: "\u{1F}", maxSplits: 1)
        return parts.count == 2 ? String(parts[0]) : nil
    }

    var remaining: Int { max(0, runTotal - runDone) }
    var runFraction: Double { runTotal == 0 ? 0 : Double(runDone) / Double(runTotal) }
    var isActive: Bool { phase == .running || phase == .pausing || phase == .stopping || phase == .waiting }
    /// Failed items that Retry would queue again.
    var failedCount: Int { failures.values.filter(isRetryable).count }

    /// The account of a failure is still one a run can go to and, for a
    /// library photo, one that takes the album selection on the pass Retry
    /// starts: a photo is retried by planning the selection to its account
    /// again. A one-off's failure for an account the choice leaves out once
    /// had its failure cleared for a run that never planned it, and the row
    /// ended "Stopped" (review of PR #68); now it stays failed, and another
    /// one-off to that account tries it again. Retry never widens a run to
    /// the whole selection for an account someone left out.
    private func isRetryable(_ failure: Failure) -> Bool {
        guard let account = failure.account, model.runnableAccounts.contains(where: { $0.id == account }) else { return false }
        guard case .asset = failure.source else { return true }
        // A run going on to it takes it on its next pass; otherwise the next
        // run, whose plan for it follows the saved choice (defaultPlans).
        if task != nil, let lane = lane(account), !lane.halted { return takesAlbums(lane) }
        return model.isIncluded(account)
    }

    /// Whether the run in progress goes to `id`.
    func isBackingUp(to id: String) -> Bool { isActive && lanes.contains { $0.account == id && !$0.halted } }

    /// "Backing up · 400 of 27,639" for an account the run goes to, with its
    /// own count once it has one; nil when it is not backing up.
    func backingUpLine(for id: String) -> String? {
        guard isBackingUp(to: id) else { return nil }
        return lane(id)?.countLine.map { "Backing up · \($0)" } ?? "Backing up now"
    }

    /// The accounts the run in progress is backing up to, in run order.
    var accountsBackingUp: [String] { isActive ? lanes.filter { !$0.halted }.map(\.account) : [] }

    /// For Diagnostics: each account's upload parallelism.
    var parallelismSummary: String {
        guard !lanes.isEmpty else { return UploadParallelism(cap: model.settings.parallelUploadCap,
                                                             automatic: model.settings.threadsAutomatic).summary }
        if lanes.count == 1 { return lanes[0].parallelism.summary }
        return lanes.map { "\(redactor.redact($0.title)): \($0.parallelism.summary)" }.joined(separator: "; ")
    }

    /// Picks, Messages media or a device import still queued. Only the
    /// primary account takes these, and only its part of a run sends them.
    var hasQueuedPrimaryOnlyWork: Bool { !picked.isEmpty || !messages.isEmpty || !deviceItems.isEmpty }

    /// Takes the primary-only work out of the queues. Picks go back to the
    /// app with their picker files, to wait for the primary; Messages media
    /// and a device import are let go (a later scan finds those Messages
    /// items again; the device keeps its files). Only while no run is going.
    /// - Returns: the picks, their files, and how many items were let go.
    func setAsidePrimaryOnlyWork() -> (picked: [String], files: [String: URL], dropped: Int) {
        guard task == nil else { return ([], [:], 0) }
        let held = picked
        let files = pickedFiles.filter { held.contains($0.key) }
        for id in held { pickedFiles[id] = nil }
        picked = []
        let dropped = messages.count + deviceItems.count
        messages = []
        conversations = ConversationAlbums()
        conversationsRead = false
        deviceItems = []
        deviceSource?.releaseSelectedDeviceAfterImport()
        deviceSource = nil
        deviceAlbumName = nil
        deviceReclaimRequested = false
        return (held, files, dropped)
    }

    /// Forgets failed picks, Messages media and device items, so that Retry
    /// cannot send what the old primary account was to take to a new one.
    func forgetPrimaryOnlyFailures() {
        failures = failures.filter { if case .asset = $0.value.source { true } else { false } }
        discardPickedFiles()
    }
    /// Google's words for each failed row, for the diagnostic report.
    var failureMessages: [String] { activity.compactMap { $0.isFailed ? ($0.detail ?? $0.status.label) : nil } }

    /// "12.3 MB/s, about 14 min left" while a run is uploading, over every
    /// account; nil before there is a speed to show, and while it waits (the
    /// wait line says why).
    func speedLine(at now: Date = Date()) -> String? {
        guard phase == .running || phase == .pausing else { return nil }
        return ThroughputMeter.describe(bytesPerSecond: meter.bytesPerSecond(at: now),
                                        secondsLeft: meter.secondsLeft(remaining: remaining, at: now))
    }

    // MARK: - Controls

    /// The next start goes to these accounts (AccountRunner's pass); nil
    /// goes back to the active account.
    func prepare(_ plans: [LanePlan]?) {
        nextPlans = plans
    }

    func start(trigger: RunTrigger = .manual) {
        // Nothing starts while an update is replacing the app under it.
        guard !AppUpdateHold.active else { return }
        // Every path that backs up (picks, Messages media, Retry, Resume)
        // ends here, so Replicate is refused for all of them at once.
        guard !refusedByReplicate(trigger) else { return }
        guard task == nil else {
            if phase == .pausing { phase = .running }
            // Asked for in person while an automatic run holds for battery
            // or a metered network: the person's choice wins, as it would
            // have had this been the run that started.
            if trigger.overridesConditions { overridesConditions = true }
            return
        }
        let plans = nextPlans ?? defaultPlans()
        nextPlans = nil
        phase = .running
        overridesConditions = trigger.overridesConditions
        task = Task { [weak self] in
            let ended = await self?.run(trigger: trigger, plans: plans) ?? .halted
            guard let self else { return }
            self.finishRun()
            self.task = nil
            self.lastRun = Date()
            if self.phase == .paused {
                // Resume carries on to every account the run was going to.
                self.nextPlans = plans
            } else {
                self.phase = .idle
            }
            // Photos picked while the last pass was finishing were never
            // planned; failed picks were dropped by run(), and a halted run
            // (stop, fatal error, the primary's part ended early) does not
            // restart, so this ends.
            let queued = !self.picked.isEmpty || !self.messages.isEmpty
            if ended == .ranOut, self.phase == .idle, queued || self.retryRequested || !self.retryAccounts.isEmpty {
                self.start(trigger: self.retryRequested || !self.retryAccounts.isEmpty ? .retry : trigger)
            }
        }
    }

    /// A run started by itself (picks, Messages media, Retry, Resume, a
    /// link): the active account, which is the primary, with the selection
    /// when the choice includes it, and any account whose failures Retry
    /// queued since its last run.
    private func defaultPlans() -> [LanePlan] {
        var plans: [LanePlan] = []
        if let active = model.activeAccountID {
            plans.append(LanePlan(account: active, photos: !messagesOnly && model.isIncluded(active), followsChoice: true))
        }
        for account in retryAccounts where !plans.contains(where: { $0.account == account })
            && model.runnableAccounts.contains(where: { $0.id == account }) {
            plans.append(LanePlan(account: account, photos: true, followsChoice: true))
        }
        retryAccounts = []
        return plans
    }

    /// Replicate holds every account, so nothing is queued for a run that
    /// would not start: a queued device import would also keep its device locked.
    /// The refusal is said where the person looks, as for a refused sign-in.
    private func refusedByReplicate(_ trigger: RunTrigger) -> Bool {
        guard model.isReplicating else { return false }
        if !trigger.isAutomatic {
            lastError = "Replicate is running. Start this again when it ends."
            model.log(.run, "Nothing was queued: Replicate is running. Start it again once Replicate ends.")
        }
        return true
    }

    /// A hand-picked selection, uploaded ahead of the albums.
    /// - Parameter files: files the picker handed over for picks PhotoKit
    ///   cannot see (hidden photos when the Hidden album is locked).
    func backUp(picked ids: [String], files: [String: URL] = [:]) {
        // The copies of hidden picks live in the temp folder until a run uses them:
        // a refused request would leave them there until the next launch.
        guard !refusedByReplicate(.picker) else {
            for url in files.values { PickedFile.discard(url) }
            return
        }
        for (id, url) in files {
            if let old = pickedFiles[id], old != url { PickedFile.discard(old) }
            pickedFiles[id] = url
        }
        picked.append(contentsOf: ids.filter { !picked.contains($0) })
        start(trigger: .picker)
    }

    /// Messages attachments are outside PhotoKit. Their content-hash ids share
    /// the confirmed-upload state, while their separate queue lets this run
    /// without Photos permission or a selected album.
    ///
    /// `albums` are the conversations that are on, as just read: their items
    /// go into an album each once uploaded, also the ones uploaded earlier,
    /// so a run can have album work and nothing to upload.
    func backUp(messages items: [MessagesMediaItem], conversations albums: ConversationAlbums = ConversationAlbums(),
                includingPhotos: Bool, trigger: RunTrigger = .manual) {
        guard !refusedByReplicate(trigger) else { return }
        // A queued item read again takes what the newer read knows of it:
        // the date of its message and the conversations it is in.
        let read = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        messages = messages.map { read[$0.id] ?? $0 }
        let queued = Set(messages.map(\.id))
        let pending = items.filter { model.state.uploaded[$0.id] == nil && !queued.contains($0.id) }
        messages.append(contentsOf: pending)
        // The newest read stands, and each album gets its one try again.
        conversations = albums
        conversationsTried = []
        dropConversationsTurnedOff()
        // Items a primary's part that ended early left queued start the run
        // as new ones would: the scan finds them again, already queued.
        guard !messages.isEmpty || hasConversationWork(in: model.state) || hasArchiveWork(in: model.state) else {
            // Nothing to do, and no run to hand it to: nothing is kept.
            if task == nil {
                conversations = ConversationAlbums()
                conversationsRead = false
            }
            return
        }
        conversationsRead = true
        // A run already going keeps its photos: Messages-only may narrow a
        // run that is about to start, never one in progress.
        if task == nil {
            messagesOnly = !includingPhotos
        } else if includingPhotos {
            messagesOnly = false
        }
        start(trigger: trigger)
    }

    /// Queue explicit media from a directly connected device. These are not
    /// Photos albums; one optional destination album name is supplied by the
    /// person importing and is created in Google Photos by the normal bridge.
    func backUp(device items: [DeviceMediaItem], source: ConnectedDeviceSource, destinationAlbumName: String?,
                reclaimOriginals: Bool = false) {
        guard !refusedByReplicate(.picker) else { return }
        let queued = Set(deviceItems.map(\.id))
        let pending = DeviceImportPlan.selected(items, ids: Set(items.map(\.id)))
            .filter { model.state.uploaded[$0.id] == nil && !queued.contains($0.id) }
        guard !pending.isEmpty else { return }
        guard source.lockSelectedDeviceForImport() else {
            lastError = "Choose a connected device before starting this import."
            return
        }
        deviceItems.append(contentsOf: pending)
        deviceSource = source
        let trimmed = destinationAlbumName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        deviceAlbumName = trimmed.isEmpty ? nil : trimmed
        deviceReclaimRequested = reclaimOriginals
        start(trigger: .picker)
    }

    /// While waiting, this ends the wait at once: no bridge is running then.
    func pauseAfterCurrent() {
        if phase == .running || phase == .waiting { phase = .pausing }
    }

    func resume() {
        if phase == .paused { phase = .idle }
        start()
    }

    /// The run keeps reading each bridge until it exits, so every item Google
    /// confirmed before the stop is still recorded; cancelling the task would
    /// end that read early. A run that is waiting has no bridge, and leaves
    /// its wait within a second.
    func stop() {
        reclaimGeneration &+= 1
        picked = []
        discardPickedFiles()
        messages = []
        conversations = ConversationAlbums()
        conversationsRead = false
        deviceItems = []
        nextPlans = nil
        retryAccounts = []
        deviceSource?.cancelDownload()
        verifier.terminate()
        guard task != nil else {
            // A queued or paused run can hold the device selection without a
            // task yet. Stopping it must release that lock before returning.
            deviceSource?.releaseSelectedDeviceAfterImport()
            deviceSource = nil
            deviceAlbumName = nil
            deviceReclaimRequested = false
            phase = .idle
            return
        }
        phase = .stopping
        waitReason = nil
        for lane in lanes { lane.bridge.terminate() }
        // At once, not when the pass ends: a step may be waiting for its
        // export ahead, whose item in progress can be a long iCloud download.
        discardStagedAhead()
    }

    /// Stop, then wait (bounded) until the run has recorded what it got.
    func stopAndWait(timeout: Duration = .seconds(15)) async {
        guard isActive else { return }
        stop()
        let deadline = ContinuousClock.now + timeout
        while isActive, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
    }

    func clearFinished() {
        activity.removeAll { $0.status.isFinished }
    }

    /// Queue one failed row again (a photo, a pick or a Messages item).
    /// Ignored while stopping: the stop is about to clear the queues, and the
    /// row would wait for a run that never comes.
    func retry(_ row: String) {
        guard phase != .stopping, !refusedByReplicate(.manual), requeue(row) else { return }
        startRetry()
    }

    /// Queue every failed item again, for each account it failed for.
    func retryFailed() {
        guard phase != .stopping, !refusedByReplicate(.manual) else { return }
        let requeued = Array(failures.keys).filter { requeue($0) }
        guard !requeued.isEmpty else { return }
        startRetry()
    }

    func canRetry(_ row: String) -> Bool { phase != .stopping && failures[row].map(isRetryable) == true && !isBusy(row) }

    /// Being sent now, or queued to be: Retry must not reset its attempts.
    /// (A failure of this run stays in its queue until the next prune; that
    /// does not count as queued.)
    private func isBusy(_ row: String) -> Bool {
        if inFlight.contains(row) { return true }
        let id = Self.assetID(ofRow: row)
        if let account = Self.account(ofRow: row), lane(account)?.failedAssets.contains(id) == true { return false }
        return picked.contains(id) || messages.contains { $0.id == id } || deviceItems.contains { $0.id == id }
    }

    private func requeue(_ row: String) -> Bool {
        guard let failure = failures[row], isRetryable(failure), !isBusy(row), let account = failure.account else { return false }
        failures[row] = nil
        let id = Self.assetID(ofRow: row)
        if let lane = lane(account), task != nil {
            lane.failedAssets.remove(id)
            lane.retries.forget(id)
            // A failure of this run stops counting; the item counts again
            // when it is sent.
            lane.tally.requeued(id)
            syncRunCounts(lane)
        }
        // The account's next run plans it again; one going now may not be
        // going to that account.
        if !retryAccounts.contains(account) { retryAccounts.append(account) }
        switch failure.source {
        case .asset: break
        case .picked: if !picked.contains(id) { picked.append(id) }
        case let .messages(item): if !messages.contains(where: { $0.id == id }) { messages.append(item) }
        case let .device(item): if !deviceItems.contains(where: { $0.id == id }) { deviceItems.append(item) }
        }
        update(row) {
            $0.status = .waiting("Waiting to retry")
            $0.retryable = nil
        }
        return true
    }

    private func startRetry() {
        if phase == .paused { phase = .idle }
        // Retry is a request to run; a run about to pause carries on.
        if phase == .pausing { phase = .running }
        if task == nil {
            start(trigger: .retry)
        } else {
            // Accounts the run is going to take theirs on its next pass; the
            // others when it ends (start()'s restart).
            retryAccounts.removeAll { account in lanes.contains { $0.account == account && !$0.halted } }
            retryRequested = true
            overridesConditions = true
        }
    }

    #if DEBUG
    /// One account's part of a fixture run: its own count and how many
    /// uploads go to it at a time.
    struct FixtureLane {
        var account: String
        var total: Int
        var done: Int
        var atOnce: Int
    }

    /// Snapshot fixtures only: a populated engine to draw. With `lanes` the
    /// run goes to those accounts at once and, as in a real run, its counts
    /// are their sums, so `runTotal` and `runDone` are not used.
    func applyFixture(activity: [ActivityItem], runTotal: Int, runDone: Int, phase: Phase,
                      lastRun: Date?, waitReason: WaitReason? = nil, lastError: String? = nil,
                      lanes fixtureLanes: [FixtureLane] = []) {
        self.activity = activity
        lanes = fixtureLanes.map { item in
            let lane = AccountLane(plan: LanePlan(account: item.account, photos: true, followsChoice: true),
                                   title: model.accounts.first { $0.id == item.account }?.title ?? "Google account", auth: "",
                                   parallelism: UploadParallelism(cap: item.atOnce, automatic: false),
                                   record: RunRecord(kind: .photos, trigger: .manual, conditions: nil))
            lane.tally = RunTally(total: item.total, done: item.done)
            return lane
        }
        self.fixtureTally = fixtureLanes.isEmpty ? RunTally(total: runTotal, done: runDone) : nil
        self.phase = phase
        self.lastRun = lastRun
        self.waitReason = waitReason
        self.lastError = lastError
    }

    /// Tests only: the pick queue set without starting a run, so planPass
    /// can be read without exporting anything (exports reach PhotoKit).
    func setPickedForTesting(_ ids: [String]) {
        picked = ids
    }

    /// Tests only: each account's plan for one pass of a run to `plans`, all
    /// planned together as the run plans them (re-baselines and holds
    /// included), and the shared batches they make, without exporting or
    /// sending anything.
    func planPassForTesting(_ plans: [LanePlan], settings: BackupSettings) -> (steps: [String: [PlannedStep]], pass: SharedPass) {
        let lanes = plans.map(makeLane)
        let steps = lanes.map { ($0.account, planPass(for: $0, settings: settings)) }
        return (Dictionary(steps, uniquingKeysWith: { first, _ in first }),
                SharedPass(plans: steps, batchSize: settings.batchSize))
    }

    /// Tests only: where the next start goes, as AccountRunner prepared it.
    var preparedPlansForTesting: [LanePlan]? { nextPlans }
    #endif

    /// The steps a run started now would plan for the active account, as
    /// its part of the first pass.
    func planPass(settings: BackupSettings) -> [PlannedStep] {
        guard let plan = defaultPlansPreview().first else { return [] }
        return planPass(for: makeLane(plan), settings: settings)
    }

    private func defaultPlansPreview() -> [LanePlan] {
        guard let active = model.activeAccountID else { return [] }
        return [LanePlan(account: active, photos: !messagesOnly && model.isIncluded(active), followsChoice: true)]
    }

    // MARK: - The run

    private var shouldHalt: Bool {
        phase == .stopping || phase == .pausing
    }

    private enum Ended: Equatable {
        /// Out of work: what was queued meanwhile may start another run.
        case ranOut
        /// Stop, pause, a fatal error, nothing to run with, or the primary's
        /// part ended early with its queues left.
        case halted
    }

    private func lane(_ account: String) -> AccountLane? { lanes.first { $0.account == account } }

    private var primaryLane: AccountLane? { lanes.first(where: isPrimary) }

    /// Read when it matters, not at the run's start: only the primary may be
    /// sent a hidden photo, picks, Messages media or a device import.
    private func isPrimary(_ lane: AccountLane) -> Bool { lane.account == model.primaryAccount?.id }

    private func makeLane(_ plan: LanePlan) -> AccountLane {
        let settings = model.settings
        let title = model.accounts.first { $0.id == plan.account }?.title ?? "Google account"
        return AccountLane(plan: plan, title: title, auth: model.credential(for: plan.account) ?? "",
                           parallelism: UploadParallelism(cap: settings.parallelUploadCap, automatic: settings.threadsAutomatic),
                           record: RunRecord(kind: .photos, trigger: .manual, conditions: nil))
    }

    /// Whether this pass backs up the album selection to the lane's account:
    /// asked for, still signed in, and, for the saved choice, still included.
    private func takesAlbums(_ lane: AccountLane) -> Bool {
        lane.plan.photos && (!lane.plan.followsChoice || model.isIncluded(lane.account))
            && model.runnableAccounts.contains { $0.id == lane.account }
    }

    private func run(trigger: RunTrigger, plans: [LanePlan]) async -> Ended {
        lastError = nil
        meter = ThroughputMeter()
        rateLimits.runStarted()
        unstartedRecord = nil
        let messagesAlone = (!messages.isEmpty || conversationsRead) && picked.isEmpty && deviceItems.isEmpty
        lanes = plans.map { plan in
            let lane = makeLane(plan)
            let messagesPart = messagesAlone && plan.account == model.primaryAccount?.id && !plan.photos
            lane.record = RunRecord(kind: messagesPart ? .messagesMedia : .photos, trigger: trigger, conditions: model.conditions.summary)
            return lane
        }
        // Assets are planned afresh for every account this run takes the
        // selection to, so their earlier failures there are tried again
        // anyway; another account's stay (isRetryable). A pick or a Messages
        // item is only tried again if Retry queues it.
        if !messagesOnly {
            let planned = Set(lanes.filter(takesAlbums).map(\.account))
            failures = failures.filter { _, failure in
                guard case .asset = failure.source else { return true }
                return failure.account.map { !planned.contains($0) } ?? false
            }
        }
        retryAccounts.removeAll { account in plans.contains { $0.account == account } }
        #if DEBUG
        mostAccountsSendingForTesting = 0
        #endif
        model.diagnostics.runActive = true

        guard !lanes.isEmpty else {
            lastError = "Sign in with Google in Settings to start backing up."
            unstartedRecord = RunRecord(kind: messagesAlone ? .messagesMedia : .photos, trigger: trigger, conditions: model.conditions.summary)
            endQueues()
            return .halted
        }
        guard let runtime = BridgeRuntime.locate() else {
            haltEveryLane("The uploader runtime is missing; build the app with scripts/build-app.sh.")
            endQueues()
            return .halted
        }
        self.runtime = runtime
        for lane in lanes where lane.auth.isEmpty {
            halt(lane, "Sign in with Google in Settings to start backing up.")
        }
        holdAwake()
        defer {
            for lane in lanes { lane.bridge.close() }
            endQueues()
            endAllWaits()
            allowSleep()
        }

        announced = false
        // Passes repeat because one pass can make work for the next: an asset
        // uploaded for All Photos may also belong to a mirrored album.
        while !shouldHalt, lanes.contains(where: { !$0.halted }) {
            retryRequested = false
            let primary = primaryLane.flatMap { $0.halted ? nil : $0 }
            let queued = primary.map { !messages.isEmpty || !deviceItems.isEmpty || hasConversationWork(in: record($0)) } ?? false
            // Messages media alone (a Messages-only run, or the primary's
            // part of a pass whose photos go nowhere): no pass over the albums.
            let albums = lanes.contains { !$0.halted && takesAlbums($0) } || !picked.isEmpty
            guard albums || queued else { break }
            var pass = SharedPass(plans: [], batchSize: 1)
            if albums {
                await model.reloadAlbums()
                let working = lanes.filter { !$0.halted && (takesAlbums($0) || (isPrimary($0) && !picked.isEmpty)) }
                pass = sharedPass(working, settings: model.settings)
                for lane in working { planned(lane, pass.uploads[lane.account] ?? 0) }
                announce(trigger: trigger)
            }
            guard !pass.isEmpty || queued else { break }

            let progressed = await execute(pass, queues: queued ? primary : nil, trigger: trigger, settings: model.settings)
            if phase == .stopping { return .halted }
            if !progressed, !retryRequested { break }
        }
        if phase == .pausing { phase = .paused }
        if phase == .stopping || phase == .paused || lanes.allSatisfy(\.halted) { return .halted }
        // The primary's part ended early: its queues wait for its next run
        // rather than make this one start again at once.
        if primaryLane?.halted == true, hasQueuedPrimaryOnlyWork { return .halted }
        // Photos go first (#148): the archive step runs once this run's
        // Photos passes have nothing left. A conversation's item that is also
        // a Photos item has its Photos record by then and stays in the main
        // view; archived before it, it could not be brought back (Google
        // keeps one copy, and the app has no unarchive).
        if conversationsRead, let primary = primaryLane, !primary.halted {
            await archiveConversations(primary)
            if phase == .pausing { phase = .paused }
            if phase == .stopping || phase == .paused { return .halted }
        }
        return .ranOut
    }

    /// One batch of the device import, else of Messages media: the primary's
    /// alone, in its own lane ahead of its share of the pass, while the other
    /// lanes walk theirs (issue #70).
    private func sendPrimaryQueues(_ lane: AccountLane, trigger: RunTrigger) async -> Outcome {
        guard let runtime else { return .halt }
        deviceItems.removeAll { record(lane).uploaded[$0.id] != nil || lane.failedAssets.contains($0.id) }
        if !deviceItems.isEmpty {
            guard let deviceSource else {
                for item in deviceItems { fail(item.id, lane: lane, "The connected device is no longer available.", retryable: true) }
                return .progressed
            }
            let batch = deviceReclaimRequested
                ? deviceSource.batchKeepingPairsTogether(deviceItems, limit: model.settings.batchSize)
                : Array(deviceItems.prefix(model.settings.batchSize))
            planned(lane, batch.count)
            announce(trigger: trigger)
            let album = deviceAlbumName.map { (id: "device-album:\($0)", title: $0) }
            if await upload(device: batch, source: deviceSource, album: album, lane: lane,
                            accountEmail: record(lane).accountEmail, reclaimGeneration: reclaimGeneration, runtime: runtime,
                            settings: model.settings) == .halt { return endPart(lane) }
            return .progressed
        }
        dropConversationsTurnedOff()
        messages.removeAll { record(lane).uploaded[$0.id] != nil || lane.failedAssets.contains($0.id) }
        if !messages.isEmpty {
            let batch = Array(messages.prefix(model.settings.batchSize))
            planned(lane, batch.count)
            announce(trigger: trigger)
            // Every item of a batch ends uploaded or failed (or the run
            // halts), so the next batch is always different.
            if await upload(messages: batch, lane: lane, settings: model.settings) == .halt { return endPart(lane) }
            return .progressed
        }
        return await fileConversations(lane)
    }

    // MARK: - Conversation albums

    /// Off means off at once, whatever brought the item here: read before
    /// the switch was turned, kept over a pause, left by a run that ended
    /// early or put back by Retry. The album is not filled, and an item read
    /// only for conversations that are now off is not sent, unless all
    /// Messages media is on, when it is Messages media like any other.
    private func dropConversationsTurnedOff() {
        let on = Set(model.settings.messagesChats)
        conversations.albums.removeAll { !(MessagesChatBackup.chatKey(of: $0.id).map(on.contains) ?? false) }
        guard !model.settings.messagesMedia else { return }
        messages.removeAll { !$0.chats.isEmpty && $0.chats.isDisjoint(with: on) }
    }

    /// Of these ids, the queued items read only for conversations that are
    /// off now. Asked again after every wait: offline, on battery or held by
    /// Google a batch can wait for hours, and the switch can be turned
    /// meanwhile.
    private func turnedOff(_ ids: [String]) -> Set<String> {
        guard !model.settings.messagesMedia else { return [] }
        let on = Set(model.settings.messagesChats), asked = Set(ids)
        return Set(messages.lazy.filter { asked.contains($0.id) && !$0.chats.isEmpty && $0.chats.isDisjoint(with: on) }.map(\.id))
    }

    /// A conversation's items that are uploaded and not yet in its album.
    private func conversationAdds(_ album: AlbumSnapshot, _ state: BackupState) -> [String] {
        let filed = state.mirrors[album.id]?.addedAssetIDs ?? []
        return album.assetIDs.filter { state.uploaded[$0] != nil && !filed.contains($0) }
    }

    /// Whether the queue has album work left: an uploaded item not yet in
    /// its conversation's album.
    private func hasConversationWork(in state: BackupState) -> Bool {
        conversations.albums.contains { !conversationsTried.contains($0.id) && !conversationAdds($0, state).isEmpty }
    }

    /// What the archive step looks at: each conversation that is on, with
    /// what was read of it now and what its album already holds. The second
    /// part lets an item be archived after its file left Messages (backed
    /// up, then cleared there): its record kept the SHA-1.
    private func archiveAlbums(_ state: BackupState) -> [AlbumSnapshot] {
        let read = Dictionary(conversations.albums.map { ($0.id, $0.assetIDs) }, uniquingKeysWith: { first, _ in first })
        return model.settings.messagesChats.sorted().compactMap { key in
            let id = MessagesChatBackup.albumID(for: key)
            let members = Set(read[id] ?? []).union(state.mirrors[id]?.addedAssetIDs ?? [])
            return members.isEmpty ? nil : AlbumSnapshot(id: id, title: "", kind: .user, assetIDs: members.sorted())
        }
    }

    private func hasArchiveWork(in state: BackupState) -> Bool {
        model.settings.messagesChatsArchive && !WhatsAppArchive.due(albums: archiveAlbums(state), state: state).isEmpty
    }

    /// The conversations' part of the primary's queue, once its uploads are
    /// through: each album's new members, 500 a request as for a Photos
    /// album. The album's id is recorded after each request, so a run cut
    /// short leaves an album the app knows and fills further. No hold on many
    /// adds here, unlike a linked Photos album: the album is the app's own.
    private func fileConversations(_ lane: AccountLane) async -> Outcome {
        for album in conversations.albums where !conversationsTried.contains(album.id) {
            let adds = conversationAdds(album, record(lane))
            guard !adds.isEmpty else { continue }
            conversationsTried.insert(album.id)
            var outcome = Outcome.nothing
            for start in stride(from: 0, to: adds.count, by: BackupPlanner.albumBatchSize) {
                let before = record(lane).mirrors[album.id]?.addedAssetIDs.count ?? 0
                let step = await addToAlbum(Array(adds[start..<min(start + BackupPlanner.albumBatchSize, adds.count)]),
                                            albumID: album.id, albumTitle: album.title, lane: lane)
                let filed = (record(lane).mirrors[album.id]?.addedAssetIDs.count ?? 0) - before
                // Counts only: a conversation is never named in the timeline.
                if filed > 0 { model.log(.messages, "Added \(Self.items(filed)) to a conversation's album\(to(lane)).") }
                if step == .halt { return endPart(lane) }
                // Refused, or none of it could be added: the rest of this
                // album waits for the next backup.
                guard step == .progressed else { break }
                outcome = .progressed
            }
            if outcome == .progressed { return .progressed }
        }
        return .nothing
    }

    private static func items(_ count: Int) -> String {
        "\(count.formatted()) item\(count == 1 ? "" : "s")"
    }

    /// Takes out of the main view what its conversation's album holds, by
    /// the rule WhatsApp chats follow (WhatsAppArchive): never what Google
    /// already had, never what is also a Photos item. What fails is due
    /// again next run.
    private func archiveConversations(_ lane: AccountLane) async {
        guard model.settings.messagesChatsArchive, !shouldHalt else { return }
        let albums = archiveAlbums(record(lane))
        guard !WhatsAppArchive.due(albums: albums, state: record(lane)).isEmpty else { return }
        let files = conversations.items
        let covered = conversations.covered
        let holders = albums.reduce(into: [String: Set<String>]()) { holders, album in
            guard let key = MessagesChatBackup.chatKey(of: album.id) else { return }
            for id in album.assetIDs { holders[id, default: []].insert(key) }
        }
        let chats = ChatArchiveChats(albums: albums, chatKey: { MessagesChatBackup.chatKey(of: $0) }, sha1: { id in
            if let item = files[id] { return await Task.detached(priority: .utility) { item.archiveRead() }.value }
            // Not among what was read. Its file has left Messages only if
            // every conversation that holds it was read whole this time.
            // Otherwise nobody looked (the read failed, or the conversation
            // was turned on since) and it is asked again next time: written
            // off, it would stay in the main view for good.
            let held = holders[id] ?? []
            return !held.isEmpty && held.isSubset(of: covered) ? .gone : .unreadable
        })
        let host = WhatsAppArchiveHost(
            isOn: { self.model.settings.messagesChatsArchive },
            isHalting: { self.shouldHalt || lane.halted },
            isHeld: { _ in self.holdingCondition() != nil || self.rateLimits.hold(lane.account, at: Date()) != nil },
            chatsOn: { Set(self.model.settings.messagesChats) },
            record: { _ in self.record(lane) },
            keep: { _, change in
                self.change(lane, change)
                self.save(lane)
            },
            archive: { _, keys throws(GooglePhotosError) in try await self.archive(keys, lane: lane) })
        holdAwake()
        let outcome = await WhatsAppArchive.run(accounts: [lane.account], chats: chats, photos: [], host: host)
        if outcome.archived > 0 {
            model.log(.messages, "Archived \(Self.items(outcome.archived)) now in a conversation's album\(to(lane)).")
        }
        let left = outcome.failed + outcome.refused
        if left > 0, phase != .stopping {
            model.log(.messages, "\(Self.items(left)) in a conversation's album could not be archived; the next backup tries again.")
        }
    }

    /// One archive call. Google refusing these keys is told apart from the
    /// account or the network failing, which ends the step for this run.
    private func archive(_ keys: [String], lane: AccountLane) async throws(GooglePhotosError) {
        guard let runtime else { throw .network("no bridge") }
        var accepted = false, refused = false
        var fatal: (FatalKind, String)?
        do {
            _ = try await lane.bridge.run(.archive(lane.auth, dedupKeys: keys), runtime: runtime,
                                          workDirectory: model.paths.logs, log: model.paths.bridgeLog) { event in
                switch event {
                case .archived: accepted = true
                case .archiveFailed: refused = true
                case let .fatal(kind, message): fatal = (kind, message)
                default: break
                }
            }
        } catch {
            throw .network("the bridge ended")
        }
        if let (kind, message) = fatal {
            switch kind {
            case .rateLimit:
                throw .rateLimited
            case .auth:
                halt(lane, AppModel.describe(kind, message))
                model.log(.account, AppModel.describe(kind, message), problem: true)
                throw .auth("refused")
            case .network:
                throw .network("no answer")
            default:
                throw .invalidResponse("archive")
            }
        }
        if refused { throw .http(status: 400, message: "refused") }
        guard accepted else { throw .invalidResponse("archive") }
    }

    /// A part that answered `.halt`: the whole run on Stop, else this
    /// account's part ends and the others carry on.
    private func endPart(_ lane: AccountLane) -> Outcome {
        if phase != .stopping, phase != .pausing { lane.halted = true }
        return .halt
    }

    /// Every account's plan for one pass, merged so each photo is exported
    /// once. Picks go only into the primary's plan; another account gets
    /// only what its own plan (and so its guards) give it.
    private func sharedPass(_ lanes: [AccountLane], settings: BackupSettings) -> SharedPass {
        SharedPass(plans: lanes.map { ($0.account, planPass(for: $0, settings: settings)) }, batchSize: settings.batchSize)
    }

    /// One account's pass over the Photos library: the picks first (the
    /// primary only), then the selected albums when the run takes them to
    /// it. Read every pass, so unticking an account mid-run stops its albums
    /// at the next pass. Only the primary may be sent a hidden photo the
    /// albums list (and never into an album): another account never gets one.
    private func planPass(for lane: AccountLane, settings: BackupSettings) -> [PlannedStep] {
        let takes = takesAlbums(lane)
        let primary = isPrimary(lane)
        let albums = takes ? model.albums.map(\.snapshot) : []
        if settings.mirrorAlbums, takes { rebaselineUnknownMirrors(in: albums + model.unlistedAlbums, lane: lane) }
        if settings.reuploadEdits { stampEarlierUploads(in: albums, lane: lane) }
        var steps: [PlannedStep] = []
        if primary {
            picked.removeAll { record(lane).uploaded[$0] != nil || lane.failedAssets.contains($0) }
            steps = BackupPlanner.plan(picked: picked, state: record(lane), batchSize: settings.batchSize)
        }
        #if DEBUG
        if let standIns = standInsForTesting {
            let state = record(lane)
            let ids = takes ? standIns.map(\.id).filter { state.uploaded[$0] == nil && !lane.failedAssets.contains($0)
                && !lane.tally.confirmedIDs.contains($0) } : []
            let size = max(1, settings.batchSize)
            return steps + stride(from: 0, to: ids.count, by: size).map {
                .upload(albumID: "stand-ins", albumTitle: nil, assetIDs: Array(ids[$0..<min($0 + size, ids.count)]))
            }
        }
        #endif
        // What this run already confirmed is never planned again in it,
        // not even as an edit (Photos' analysis or a favourite can move
        // its date mid-run), so every asset goes to Google at most once
        // per run and re-uploads cannot keep the passes going.
        steps += BackupPlanner.plan(albums: albums, state: record(lane), mirrorAlbums: settings.mirrorAlbums,
                                    batchSize: settings.batchSize,
                                    excludingAssets: lane.failedAssets.union(primary ? picked : []).union(lane.tally.confirmedIDs),
                                    excludingAlbums: lane.failedAlbums, reuploadEdits: settings.reuploadEdits,
                                    uploadsHidden: primary, albumAddsThisRun: lane.albumAddsThisRun)
        if settings.mirrorAlbums { holdAlbumAdds(in: albums, lane: lane) }
        return steps
    }

    /// Guard C (2): adds held back from an album that already exists are
    /// kept in its record until the owner chooses (a hold caused by this
    /// run's earlier adds would otherwise go in by itself next run), and go
    /// in the timeline as a problem once per album and run; the Overview
    /// offers "Add them" and "Skip" for each (AppModel.heldAlbumAdds).
    /// Per account: each account's record holds its own.
    private func holdAlbumAdds(in albums: [AlbumSnapshot], lane: AccountLane) {
        let held = BackupPlanner.heldAlbumAdds(albums: albums, state: record(lane), albumAddsThisRun: lane.albumAddsThisRun)
        // Only a hold that grew is news: one already waiting is on the
        // Overview, and a problem line every run would bury the timeline.
        let grown = held.filter { album in change(lane) { $0.holdAlbumAdds(album.albumID, assetIDs: album.assetIDs) } ?? false }
        if !grown.isEmpty { save(lane) }
        for album in grown where lane.heldAlbumsLogged.insert(album.albumID).inserted {
            let photos = Self.photos(album.assetIDs.count)
            model.log(.photos, "\(photos) waiting to be added to an album: more than \(BackupPlanner.linkedAlbumAddLimit) would have "
                      + "gone into a Google album that already exists, so none were sent. Add them or skip them on the Overview.",
                      problem: true)
            model.log(.photos, "Waiting for Add Them or Skip: \(photos) for \"\(album.title)\"\(to(lane)).")
        }
    }

    /// An album call Google refused outright: the album is gone, or every
    /// photo sent was. The bridge cannot tell which without re-adding a photo
    /// the album holds (which could put back one removed by hand), so nothing
    /// is uploaded again; the timeline names the album for the owner to look.
    private func logAlbumRefused(_ title: String, _ message: String, lane: AccountLane) {
        model.log(.photos, "Google Photos refused to add photos to an album (\(message)). Its Google album may have been "
                  + "deleted; nothing was sent again, and the next backup tries once more.", problem: true)
        model.log(.photos, "The album Google Photos refused is \"\(title)\"\(to(lane)).")
    }

    /// " (to x***@gmail.com)" in a plain timeline line when the run goes to
    /// several accounts; problem lines, which reach the shareable report,
    /// carry counts only.
    private func to(_ lane: AccountLane) -> String {
        lanes.count > 1 ? " (to \(lane.title))" : ""
    }

    /// Problem lines reach the shareable report (DiagnosticReport keeps the
    /// last 30), so they carry counts only; each album's title goes in a
    /// plain line beside it, which stays in the timeline.
    private static func photos(_ count: Int) -> String {
        "\(count.formatted()) photo\(count == 1 ? "" : "s")"
    }

    /// Records what an album call put in, and counts it against the run's
    /// limit for albums linked before the call. A call that creates the
    /// album passes its visible members, which may all follow uncounted.
    private func recordAlbum(_ albumID: String, googleAlbumID: String, added: [String], lane: AccountLane) {
        let members = record(lane).mirrors[albumID]?.googleAlbumID == nil
            ? conversations.albums.first { $0.id == albumID }?.assetIDs
                ?? model.albums.first { $0.id == albumID }?.snapshot.visibleAssetIDs ?? []
            : []
        let counted = change(lane) { $0.recordAlbum(albumID, googleAlbumID: googleAlbumID, added: added, members: members) } ?? 0
        if counted > 0 { lane.albumAddsThisRun[albumID, default: 0] += counted }
    }

    /// Guard C (1): a linked album found with no record of its members is
    /// never refilled, only re-baselined; the timeline says which and how
    /// many, as a problem, since something reset the record.
    private func rebaselineUnknownMirrors(in albums: [AlbumSnapshot], lane: AccountLane) {
        let rebaselined = change(lane) { $0.rebaselineUnknownMirrors(in: albums) } ?? []
        guard !rebaselined.isEmpty else { return }
        save(lane)
        for album in rebaselined {
            let photos = Self.photos(album.count)
            model.log(.photos, "A Google album had no record of what it holds, so nothing was added to it: its \(photos) are "
                      + "taken as already there, and only photos added to the album from now on go in.", problem: true)
            model.log(.photos, "The album taken as already holding its \(photos) is \"\(album.title)\"\(to(lane)).")
        }
    }

    /// Drops from the queues what is backed up or failed for this run, and
    /// ends the run-scoped Messages-only flag; on every way out of a run,
    /// including the early ones, or the next photo run would stop after the
    /// Messages queue. The queues are the primary's: they are judged against
    /// its record and its part's failures.
    private func endQueues() {
        let failed = primaryLane?.failedAssets ?? []
        let state = model.primaryAccount.flatMap { model.record(of: $0.id) } ?? model.state
        picked.removeAll { state.uploaded[$0] != nil || failed.contains($0) }
        discardPickedFiles()
        messages.removeAll { state.uploaded[$0.id] != nil || failed.contains($0.id) }
        // A paused run keeps what it was filing: Resume carries on with the
        // albums and the archive step, not with the uploads alone.
        if phase != .paused {
            conversations = ConversationAlbums()
            conversationsRead = false
        }
        conversationsTried = []
        deviceItems.removeAll { state.uploaded[$0.id] != nil || failed.contains($0.id) }
        if deviceItems.isEmpty {
            deviceSource?.releaseSelectedDeviceAfterImport()
            deviceSource = nil
            deviceAlbumName = nil
            deviceReclaimRequested = false
        }
        messagesOnly = false
    }

    private func planned(_ lane: AccountLane, _ count: Int) {
        lane.tally.planned(count)
        syncRunCounts(lane)
    }

    /// The run record mirrors the tally as it goes.
    private func syncRunCounts(_ lane: AccountLane) {
        lane.record.uploaded = lane.tally.uploaded
        lane.record.existing = lane.tally.existing
        lane.record.failed = lane.tally.failed
        lane.record.bytes = lane.tally.bytes
    }

    private func announce(trigger: RunTrigger) {
        guard !announced, runTotal > 0 else { return }
        announced = true
        let accounts = lanes.count > 1 ? " to \(lanes.count) accounts at the same time" : ""
        model.log(.run, "Started backing up \(runTotal) item\(runTotal == 1 ? "" : "s")\(accounts) (\(trigger.title))")
    }

    private func halt(_ lane: AccountLane, _ reason: String) {
        lane.halted = true
        lane.lastError = reason
        lastError = reason
    }

    private func haltEveryLane(_ reason: String) {
        for lane in lanes { halt(lane, reason) }
    }

    /// Ends each account's record and hands it to the history, once per run.
    private func finishRun() {
        allowSleep()
        model.diagnostics.runActive = false
        // No row may promise a wait the ended run will not finish: Retry
        // during a halted run, or an item held when the run gave up.
        for index in activity.indices {
            switch activity[index].status {
            case .waiting, .ready: activity[index].status = .stopped
            default: break
            }
        }
        if lanes.isEmpty, var record = unstartedRecord {
            unstartedRecord = nil
            record.finishedAt = Date()
            record.outcome = .failed(redactor.redact(lastError ?? "The run ended early."))
            finished(record, account: nil)
            return
        }
        for lane in lanes { finish(lane) }
    }

    private func finish(_ lane: AccountLane) {
        syncRunCounts(lane)
        var record = lane.record
        record.finishedAt = Date()
        if phase == .stopping {
            record.outcome = .stopped
        } else if phase == .paused {
            record.outcome = .paused
        } else if lane.halted {
            // history.json is not the report: redact before it is stored.
            record.outcome = .failed(redactor.redact(lane.lastError ?? "The run ended early."))
        } else {
            record.outcome = .completed
        }
        finished(record, account: lane.account)
    }

    private func finished(_ record: RunRecord, account: String?) {
        let key = account ?? ""
        if !record.isIdle {
            let counts = "\(record.uploaded) uploaded, \(record.existing) already in Google Photos, \(record.failed) failed"
            switch record.outcome {
            case let .failed(reason):
                // A missing runtime or credential fails every timer run the
                // same way; once in the timeline is enough.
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

    private enum Outcome { case progressed, nothing, halt }

    /// One pass: every lane walks it at the same time, each at its own pace
    /// (issue #70): the primary's queues first when `queues` is it, then its
    /// share of the shared batches, then its own album adds and edits.
    ///
    /// Measured 2026-11-05 on 0.6.2, which moved the accounts in lockstep (a
    /// batch began only when the slowest account had finished the one
    /// before): Google takes about 0.5 photos a second from each account,
    /// and three accounts gained exactly 100 photos at a time together, 1.5
    /// a second, about 80 of the link's 177 Mbit/s. A lane now waits for
    /// another only when the staging budget is full (mustWaitForStaging).
    private func execute(_ pass: SharedPass, queues primary: AccountLane?, trigger: RunTrigger,
                         settings: BackupSettings) async -> Bool {
        walkingPass = pass
        // Pause, Stop or a halt can leave batches exported and unsent.
        defer { endPass() }
        let walking = lanes.filter { lane in
            !lane.halted && (lane === primary || pass.batches.contains { !$0.sends(for: lane.account).isEmpty }
                || !(pass.rest[lane.account] ?? []).isEmpty)
        }
        let outcomes = await sideBySide(walking) { lane in
            await self.walk(pass, lane: lane, queues: lane === primary, trigger: trigger, settings: settings)
        }
        return outcomes.contains(.progressed)
    }

    /// One lane's part of a pass. Whatever ends it, the batches it still had
    /// a claim on are given up, so a lane that halts (a refused sign-in, a
    /// full account) or is held never keeps another's files on disk.
    private func walk(_ pass: SharedPass, lane: AccountLane, queues: Bool, trigger: RunTrigger,
                      settings: BackupSettings) async -> Outcome {
        defer { dropClaims(of: lane) }
        var progressed = false
        while queues, !shouldHalt, !lane.halted {
            let outcome = await sendPrimaryQueues(lane, trigger: trigger)
            if outcome == .nothing { break }
            if outcome == .halt { return .halt }
            progressed = true
        }
        for index in pass.batches.indices where !pass.batches[index].sends(for: lane.account).isEmpty {
            if shouldHalt || lane.halted { break }
            // This account's own hold (a 429, a condition) before it claims
            // the batch; the export waits only once every lane is held.
            if let outcome = await clearance(retryAt: nil, holding: [], category: .photos, waiter: lane.account) {
                if outcome == .halt { return endPart(lane) }
                break
            }
            guard let staged = await acquire(index, of: pass, lane: lane), phase != .stopping else { break }
            let outcome = await send(pass.batches[index], staged: staged, lane: lane, settings: settings)
            done(index, lane: lane)
            switch outcome {
            case .progressed: progressed = true
            case .nothing: break
            case .halt: return endPart(lane)
            }
        }
        for step in pass.rest[lane.account] ?? [] {
            if shouldHalt || lane.halted { break }
            switch await execute(step, lane: lane, settings: settings) {
            case .progressed: progressed = true
            case .nothing: break
            case .halt: return endPart(lane)
            }
        }
        return progressed ? .progressed : .nothing
    }

    /// This lane's sends from one shared batch, through its own bridge.
    private func send(_ batch: SharedPass.Batch, staged: StagedBatch, lane: AccountLane, settings: BackupSettings) async -> Outcome {
        let byID = Dictionary(staged.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var progressed = false
        for part in batch.sends(for: lane.account) {
            if shouldHalt || lane.halted { break }
            let items = part.assetIDs.compactMap { byID[$0] }.filter { !lane.failedAssets.contains($0.id) }
            guard !items.isEmpty else { continue }
            // An album call that failed may still have created the album on
            // Google's side (a lost response), so the rest of this run leaves
            // the album alone rather than create it again.
            let title = lane.failedAlbums.contains(part.albumID) ? nil : part.albumTitle
            switch await send(items, lane: lane, album: title.map { (part.albumID, $0) }, category: .photos, settings: settings) {
            case .progressed: progressed = true
            case .nothing: break
            case .halt: return .halt
            }
        }
        return progressed ? .progressed : .nothing
    }

    /// Batch `index`'s staged files for `lane`: exported by the first lane to
    /// reach it (or taken from the export ahead), shared with the others.
    /// nil when its export was stopped or held off; the lane ends its walk.
    private func acquire(_ index: Int, of pass: SharedPass, lane: AccountLane) async -> StagedBatch? {
        if slots[index] == nil {
            while mustWaitForStaging(below: index) {
                if shouldHalt || lane.halted { return nil }
                try? await Task.sleep(for: .milliseconds(200))
            }
            // Another lane may have reached it while this one waited.
            if slots[index] == nil {
                let users = pass.batches[index].accounts.filter { self.lane($0).map { !$0.halted } ?? false }
                let slot = SharedSlot(users: Set(users))
                slots[index] = slot
                reached.insert(index)
                slot.loading = Task { @MainActor in
                    let staged = await self.load(index, of: pass)
                    self.loaded(index, staged)
                    return staged
                }
            }
        }
        guard let slot = slots[index] else { return nil }
        if let staged = slot.staged { return staged }
        return await slot.loading?.value
    }

    /// Lanes wait for each other only here: with the staging budget full (or
    /// the disk at its floor), a lane reaching a batch nobody has exported
    /// waits for the slower lanes to give up older ones. Only while an older
    /// batch is held, which some other lane is still to send: the lane
    /// furthest behind never waits, so they cannot all wait at once.
    ///
    /// Issue #70 allowed instead a lagging lane re-exporting a batch already
    /// let go. Waiting is no more code, keeps each photo exported once (an
    /// iCloud original downloads once), and keeps the disk within bytesHeld
    /// however far apart the accounts drift.
    private func mustWaitForStaging(below index: Int) -> Bool {
        guard slots.keys.contains(where: { $0 < index }) else { return false }
        if heldBytes >= StagingWindow.bytesHeld { return true }
        return stagingFreeSpace().map { $0 < StagingWindow.freeSpaceFloor } ?? false
    }

    /// Bytes on disk for this pass: batches lanes hold, and exports ahead not
    /// yet reached.
    private var heldBytes: Int64 {
        slots.values.reduce(ahead.bytesReady) { $0 + ($1.staged?.bytes ?? 0) }
    }

    private func stagingFreeSpace() -> Int64? {
        let values = try? model.paths.staging.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// Which accounts each asset of `batch` goes to, among lanes still going.
    private func liveOwners(_ batch: SharedPass.Batch) -> [String: [String]] {
        Self.owners(of: batch.sends.filter { send in lane(send.account).map { !$0.halted } ?? false })
    }

    /// Exports batch `index` once for every lane that planned some of it.
    private func load(_ index: Int, of pass: SharedPass) async -> StagedBatch? {
        let batch = pass.batches[index]
        let owners = liveOwners(batch)
        let ids = batch.assetIDs.filter { owners[$0] != nil }
        var staged = await ahead.take(index) ?? StagedBatch(directories: [], ids: [])
        // Not exported yet: the whole batch, or what an export ahead left
        // when a hold stopped it part-way (it neither exported nor failed those).
        let exported = Set(staged.items.map(\.id))
        let missing = ids.filter { id in
            !exported.contains(id) && (owners[id] ?? []).contains { lane($0).map { !$0.failedAssets.contains(id) } ?? false }
        }
        if !missing.isEmpty {
            // iCloud originals download during the export, so it waits for the
            // network like the upload does.
            if let outcome = await clearance(retryAt: nil, holding: [], category: .photos, waiter: Self.exportWaiter) {
                if outcome == .halt, phase != .stopping { haltEveryLane(lastError ?? "The run ended early.") }
                markUnfinishedStopped(staged.rows)
                release(staged)
                return nil
            }
            staged.append(await stage(missing, includingHidden: batch.includingHidden, owners: owners, ahead: false))
        }
        stageAhead()
        return staged
    }

    /// A slot's export ended: kept for its lanes, or let go when none is
    /// left (each gave up meanwhile). Nobody has sent from it yet, so rows of
    /// an account no longer among its users are left unsent.
    private func loaded(_ index: Int, _ staged: StagedBatch?) {
        guard let slot = slots[index] else {
            if let staged { release(staged) }
            return
        }
        slot.loading = nil
        guard let staged else {
            slots[index] = nil
            return
        }
        slot.staged = staged
        markUnfinishedStopped(staged.rows.filter { Self.account(ofRow: $0).map { !slot.users.contains($0) } ?? false })
        if slot.users.isEmpty { letGo(index) }
    }

    /// `lane` is done with batch `index`; its files go once every lane is.
    private func done(_ index: Int, lane: AccountLane) {
        guard let slot = slots[index] else { return }
        slot.users.remove(lane.account)
        if slot.users.isEmpty, slot.staged != nil { letGo(index) }
    }

    private func letGo(_ index: Int) {
        guard let staged = slots.removeValue(forKey: index)?.staged else { return }
        release(staged)
        // Room on disk again: the export ahead may go on.
        stageAhead()
    }

    /// A lane's walk ended: the batches it had not sent from are given up,
    /// and its rows in them left unsent rather than shown as in progress.
    private func dropClaims(of lane: AccountLane) {
        for (index, slot) in slots where slot.users.contains(lane.account) {
            if let staged = slot.staged {
                markUnfinishedStopped(staged.rows.filter { Self.account(ofRow: $0) == lane.account })
            }
            done(index, lane: lane)
        }
    }

    /// The pass is over (every lane's walk returned): what is still staged
    /// for it goes.
    private func endPass() {
        discardStagedAhead()
        for slot in slots.values {
            slot.loading?.cancel()
            guard let staged = slot.staged else { continue }
            markUnfinishedStopped(staged.rows)
            release(staged)
        }
        slots = [:]
        reached = []
        walkingPass = nil
    }

    private func markUnfinishedStopped(_ rows: [String]) {
        for row in rows { update(row) { if !$0.status.isFinished { $0.status = .stopped } } }
    }

    /// Runs `part` for each lane at the same time and waits for all of them;
    /// the run shows as waiting only while every one of them waits.
    private func sideBySide(_ lanes: [AccountLane], _ part: @escaping @MainActor (AccountLane) async -> Outcome) async -> [Outcome] {
        guard !lanes.isEmpty else { return [] }
        workers = lanes.count
        let outcomes = await withTaskGroup(of: Outcome.self) { group in
            for lane in lanes {
                group.addTask { @MainActor in
                    let outcome = await part(lane)
                    // One done: the others alone decide whether the run waits.
                    self.workers = max(1, self.workers - 1)
                    self.showWaits()
                    return outcome
                }
            }
            var outcomes: [Outcome] = []
            for await outcome in group { outcomes.append(outcome) }
            return outcomes
        }
        workers = 1
        showWaits()
        return outcomes
    }

    /// Which accounts each asset of a batch goes to.
    private static func owners(of sends: [SharedPass.Send]) -> [String: [String]] {
        var owners: [String: [String]] = [:]
        for send in sends {
            for id in send.assetIDs where owners[id]?.contains(send.account) != true { owners[id, default: []].append(send.account) }
        }
        return owners
    }

    private func execute(_ step: PlannedStep, lane: AccountLane, settings: BackupSettings) async -> Outcome {
        switch step {
        case let .upload(albumID, albumTitle, assetIDs):
            // Uploads go through the shared batches; kept for completeness.
            let title = lane.failedAlbums.contains(albumID) ? nil : albumTitle
            return await upload(assetIDs, lane: lane, album: title.map { (albumID, $0) },
                                includingHidden: albumID == BackupPlanner.pickedAlbumID, settings: settings)
        case let .addToAlbum(albumID, albumTitle, assetIDs, _):
            if lane.failedAlbums.contains(albumID) { return .nothing }
            return await addToAlbum(assetIDs, albumID: albumID, albumTitle: albumTitle, lane: lane)
        case let .reupload(assetIDs):
            let changed = await checkEdits(assetIDs, lane: lane)
            guard !changed.isEmpty else { return .nothing }
            planned(lane, changed.count)
            return await upload(changed, lane: lane, album: nil, settings: settings)
        }
    }

    // MARK: - Edits

    /// Uploads from before edit stamps get one now, so a later edit shows.
    private func stampEarlierUploads(in albums: [AlbumSnapshot], lane: AccountLane) {
        let unstamped = BackupPlanner.unstampedAssets(albums: albums, state: record(lane))
        guard !unstamped.isEmpty else { return }
        change(lane) { state in
            for (id, date) in unstamped { state.refreshStamp(assetID: id, EditStamp(modified: date, edited: nil)) }
        }
        save(lane)
    }

    /// The changed assets that need uploading; a change that left Google's
    /// copy right (a favourite, a keyword) only refreshes the stamp.
    private func checkEdits(_ assetIDs: [String], lane: AccountLane) async -> [String] {
        let states = await AssetExporter.editStates(of: assetIDs)
        var changed: [String] = []
        var refreshed = false
        for id in assetIDs {
            guard let state = states[id], let modified = state.modified else {
                // Gone from the library: the export says so in the row.
                changed.append(id)
                continue
            }
            let was = record(lane).uploaded[id]?.editStamp
            switch BackupPlanner.editAction(was: was, isEdited: state.edited, editIdentity: state.identity) {
            case .refreshStamp:
                change(lane) { $0.refreshStamp(assetID: id, EditStamp(modified: modified, edited: state.edited, editIdentity: state.identity)) }
                refreshed = true
            case .upload:
                changed.append(id)
            }
        }
        if refreshed { save(lane) }
        if !changed.isEmpty { model.log(.photos, "\(changed.count) edited photo\(changed.count == 1 ? "" : "s") to back up again") }
        return changed
    }

    // MARK: - Batches

    /// One account's own upload of `assetIDs`, exported for it alone: an
    /// edited photo, which each account decides on from its own record.
    private func upload(_ assetIDs: [String], lane: AccountLane, album: (id: String, title: String)?, includingHidden: Bool = false,
                        settings: BackupSettings) async -> Outcome {
        let ids = assetIDs.filter { !lane.failedAssets.contains($0) }
        guard !ids.isEmpty else { return .nothing }
        if let outcome = await clearance(retryAt: nil, holding: [], category: .photos, waiter: lane.account) { return outcome }
        let batch = await stage(ids, includingHidden: includingHidden && isPrimary(lane), owners: Dictionary(uniqueKeysWithValues: ids.map { ($0, [lane.account]) }),
                                ahead: false)
        defer { release(batch) }
        if phase == .stopping {
            markStopped(batch.rows)
            return .halt
        }
        guard !batch.items.isEmpty else { return .nothing }
        return await send(batch.items, lane: lane, album: album, category: .photos, settings: settings)
    }

    /// Exports `assetIDs` from Photos into a new private staging folder,
    /// once for every account in `owners`. Its rows wait as ready when it
    /// runs ahead of its turn rather than look like they are uploading; see
    /// stopsExport for when it stops part-way.
    private func stage(_ assetIDs: [String], includingHidden: Bool, owners: [String: [String]], ahead: Bool) async -> StagedBatch {
        let directory = model.paths.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let rows = assetIDs.flatMap { id in (owners[id] ?? []).map { Self.row($0, id) } }
        var batch = StagedBatch(directories: [directory], ids: assetIDs, rows: rows)
        var stopped = false
        inFlight.formUnion(rows)
        let started: (String, String) -> Void = { id, filename in
            // Let go by a discard, which has already stopped these rows.
            if ahead, Task.isCancelled { return }
            for account in owners[id] ?? [] { self.show(Self.row(account, id), account: account, filename: filename, status: .exporting) }
        }
        let exported: (String, Result<ExportedAsset, Error>) -> Void = { id, result in
            // The file goes with the folder; the next run finds the item again.
            if ahead, Task.isCancelled { return }
            switch result {
            case let .success(file):
                batch.items.append(BatchItem(bridgeItem: BridgeItem(id: id, path: file.url.path, filename: file.filename),
                                             size: file.size, stamp: file.stamp, fingerprint: nil))
                for account in owners[id] ?? [] {
                    self.update(Self.row(account, id)) { $0.size = file.size; $0.status = ahead ? .ready : .hashing }
                }
            case let .failure(error):
                // A missing asset or an unreadable original: sending it again
                // within this run would fail the same way, for every account.
                for account in owners[id] ?? [] {
                    if let lane = self.lane(account) { self.fail(id, lane: lane, error.localizedDescription, retryable: false) }
                }
            }
        }
        #if DEBUG
        if let standIns = standInsForTesting {
            let files = Dictionary(standIns.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for id in assetIDs {
                guard let item = files[id] else { continue }
                started(id, item.filename)
                let staged = directory.appendingPathComponent(item.filename)
                do {
                    try FileManager.default.copyItem(at: URL(fileURLWithPath: item.path), to: staged)
                    standInExportsForTesting += 1
                    let size = Int64((try? staged.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0)
                    exported(id, .success(ExportedAsset(assetID: id, url: staged, filename: item.filename, size: size, stamp: nil)))
                } catch {
                    exported(id, .failure(error))
                }
            }
            return batch
        }
        #endif
        await AssetExporter().export(assetIDs, includingHidden: includingHidden,
                                     pickedFiles: includingHidden ? pickedFiles : [:], into: directory, shouldStop: { upcoming in
            stopped = self.stopsExport(ahead: ahead, exported: batch.bytes, upcoming: upcoming)
            return stopped
        }, started: started, finished: exported)
        batch.complete = !stopped
        return batch
    }

    /// Whether an export stops before its next item, of `upcoming` bytes if
    /// known, having written `exported`. Every export stops for Stop. One
    /// ahead of its turn also stops for Pause, when discarded, and whenever
    /// the run waits or a condition would hold it (offline, a metered
    /// network...), so it never downloads iCloud originals the settings say
    /// to hold; and when the item would take what waits on disk past
    /// StagingWindow's cap, what the pass holds past bytesHeld, or the disk
    /// below its floor. Its batch exports the rest on its turn.
    private func stopsExport(ahead isAhead: Bool, exported: Int64, upcoming: Int64?) -> Bool {
        if phase == .stopping { return true }
        guard isAhead else { return false }
        if Task.isCancelled || shouldHalt || phase == .waiting || holdingCondition() != nil { return true }
        if heldBytes + exported + (upcoming ?? 0) > StagingWindow.bytesHeld { return true }
        return !ahead.mayExport(upcoming, after: exported, freeSpace: stagingFreeSpace())
    }

    /// The batch is sent or given up by every account: its files go, and
    /// Retry may take its rows again.
    private func release(_ batch: StagedBatch) {
        inFlight.subtract(batch.rows)
        batch.removeFiles()
    }

    /// While the lanes upload, exports the batches of the pass no lane has
    /// reached yet, one at a time in order (so the one furthest behind
    /// comes first), as far as StagingWindow allows. Not while the run is
    /// held: iCloud originals download during an export, and the batch
    /// exports with its own wait once a lane reaches it. One account in a
    /// 429 hold does not hold the run while another still sends.
    ///
    /// A lane that reaches a batch this has not exported exports it itself
    /// (load), which may run beside the export ahead of another batch: each
    /// writes its own folder.
    private func stageAhead() {
        guard let pass = walkingPass, !shouldHalt, holdingCondition() == nil, everyLaneRateHeld(at: Date()) == nil,
              heldBytes < StagingWindow.bytesHeld else { return }
        var exports: [Int: (ids: [String], hidden: Bool, owners: [String: [String]])] = [:]
        for next in pass.batches.indices where !reached.contains(next) {
            let batch = pass.batches[next]
            let owners = liveOwners(batch)
            let ids = batch.assetIDs.filter { owners[$0] != nil }
            if !ids.isEmpty { exports[next] = (ids, batch.includingHidden, owners) }
        }
        aheadSteps = exports.mapValues { export in
            (export.ids, export.ids.flatMap { id in (export.owners[id] ?? []).map { Self.row($0, id) } })
        }
        ahead.stage(exports.keys.sorted()) { next in
            // Discarded before it began: discardStagedAhead has already taken
            // its rows out of flight, and stage() would put them back.
            if Task.isCancelled { return StagedBatch(directories: [], ids: [], complete: false) }
            // Held since it was queued: nothing now; the batch exports it all
            // on its turn, after its wait.
            if self.phase == .waiting || self.holdingCondition() != nil { return StagedBatch(directories: [], ids: [], complete: false) }
            guard let export = exports[next] else { return StagedBatch(directories: [], ids: [], complete: false) }
            return await self.stage(export.ids, includingHidden: export.hidden, owners: export.owners, ahead: true)
        }
    }

    /// Exports ahead that a stop or the pass's end let go, at once: their
    /// files go and their rows show as stopped, like any item a stop leaves
    /// unsent. PR #52 review: this used to wait for the export still running,
    /// whose item in progress cannot be interrupted, so a stop during a large
    /// iCloud download stayed on Stopping for minutes. That export now stops
    /// before its next item, its rows stop here, and its folder goes when
    /// PhotoKit has finished the item.
    private func discardStagedAhead() {
        let discarded = ahead.discard()
        for batch in discarded.ready {
            markStopped(batch.rows)
            release(batch)
        }
        if let index = discarded.exporting, let rows = aheadSteps[index]?.rows {
            inFlight.subtract(rows)
            for row in rows { update(row) { if !$0.status.isFinished { $0.status = .stopped } } }
        }
        aheadSteps = [:]
    }

    private func upload(messages items: [MessagesMediaItem], lane: AccountLane, settings: BackupSettings) async -> Outcome {
        // Rows appear once the batch may go, not while it is held offline.
        if let outcome = await clearance(retryAt: nil, holding: [], category: .messages, waiter: lane.account) { return outcome }
        // The queue drops them before its next batch.
        let off = turnedOff(items.map(\.id))
        let items = items.filter { !off.contains($0.id) }
        guard !items.isEmpty else { return .progressed }
        items.forEach { show(Self.row(lane.account, $0.id), account: lane.account, filename: $0.filename, status: .hashing) }
        let batch = model.paths.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let rows = items.map { Self.row(lane.account, $0.id) }
        inFlight.formUnion(rows)
        defer {
            inFlight.subtract(rows)
            try? FileManager.default.removeItem(at: batch)
        }
        let prepared = await Task.detached(priority: .utility) { () -> [BatchItem] in
            let files = FileManager.default
            do {
                try files.createDirectory(at: batch, withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: batch.path)
            } catch {
                return []
            }
            return items.compactMap { item in
                let staged = batch.appendingPathComponent(item.filename)
                guard (try? files.copyItem(at: URL(fileURLWithPath: item.path), to: staged)) != nil,
                      let hashes = MessagesMediaScanner.contentHashes(of: staged), hashes.sha256 == item.contentHash else { return nil }
                // The uploader sends the file's modified time as the photo's
                // date (#118): the copy gets the date of its message, since a
                // Messages file is dated when it was downloaded to this Mac.
                // An item read without its conversation keeps the file's own.
                if let date = item.date, MessagesMediaScanner.isBelievable(date) {
                    try? files.setAttributes([.modificationDate: date], ofItemAtPath: staged.path)
                }
                let attributes = try? files.attributesOfItem(atPath: staged.path)
                let size = (attributes?[.size] as? NSNumber)?.int64Value
                return BatchItem(bridgeItem: BridgeItem(id: item.id, path: staged.path, filename: item.filename), size: size, stamp: nil,
                                 fingerprint: nil, sha1: hashes.sha1)
            }
        }.value
        if phase == .stopping {
            markStopped(rows)
            return .halt
        }
        let preparedIDs = Set(prepared.map(\.id))
        for item in items where !preparedIDs.contains(item.id) {
            fail(item.id, lane: lane, "The Messages attachment changed or is no longer available.", retryable: false)
        }
        prepared.forEach { prepared in update(Self.row(lane.account, prepared.id)) { $0.size = prepared.size } }
        guard !prepared.isEmpty else { return .nothing }
        return await send(prepared, lane: lane, album: nil, category: .messages, settings: settings)
    }

    private func upload(device items: [DeviceMediaItem], source: ConnectedDeviceSource,
                        album: (id: String, title: String)?, lane: AccountLane, accountEmail: String?,
                        reclaimGeneration: Int,
                        runtime: BridgeRuntime, settings: BackupSettings) async -> Outcome {
        if let outcome = await clearance(retryAt: nil, holding: [], category: .photos, waiter: lane.account) { return outcome }
        let batch = model.paths.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let rows = items.map { Self.row(lane.account, $0.id) }
        inFlight.formUnion(rows)
        defer {
            inFlight.subtract(rows)
            try? FileManager.default.removeItem(at: batch)
        }
        do {
            try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: batch.path)
        } catch {
            for item in items { fail(item.id, lane: lane, "Could not create the private import folder: \(error.localizedDescription)", retryable: true) }
            return .nothing
        }
        var prepared: [BatchItem] = []
        for item in items {
            if phase == .stopping { markStopped(rows); return .halt }
            show(Self.row(lane.account, item.id), account: lane.account, filename: item.filename, status: .exporting)
            do {
                let staged = try await source.download(item, into: batch)
                let values = try staged.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard values.isRegularFile == true else { throw ConnectedDeviceSource.ImportError.missingOutput }
                let bytes = Int64(values.fileSize ?? 0)
                guard bytes > 0 else { throw ConnectedDeviceSource.ImportError.missingOutput }
                let fingerprint = try Self.fingerprint(of: staged)
                prepared.append(BatchItem(bridgeItem: BridgeItem(id: item.id, path: staged.path, filename: item.filename),
                                          size: bytes, stamp: nil, fingerprint: fingerprint))
                update(Self.row(lane.account, item.id)) { $0.size = bytes; $0.status = .hashing }
            } catch {
                fail(item.id, lane: lane, error.localizedDescription, retryable: true)
            }
        }
        guard !prepared.isEmpty else { return .nothing }
        let outcome = await send(prepared, lane: lane, album: album, category: .photos, settings: settings)
        guard outcome != .halt, deviceReclaimRequested else { return outcome }
        await verifyAndReclaim(prepared, source: source, lane: lane, accountEmail: accountEmail,
                               reclaimGeneration: reclaimGeneration, runtime: runtime)
        return outcome
    }

    /// Verification is completed while the private staging files still exist.
    /// Any missing proof, source change, bridge failure, or deletion error
    /// retains the source; the app never turns an upload acknowledgement into
    /// a deletion permission.
    private func verifyAndReclaim(_ items: [BatchItem], source: ConnectedDeviceSource, lane: AccountLane, accountEmail: String?,
                                  reclaimGeneration: Int, runtime: BridgeRuntime) async {
        let verifiedInputs = items.compactMap { item -> OriginalVerificationItem? in
            guard let record = record(lane).uploaded[item.id], let fingerprint = item.fingerprint else { return nil }
            return OriginalVerificationItem(id: item.id, path: item.bridgeItem.path, mediaKey: record.mediaKey,
                                            expectedSHA256: fingerprint.sha256, expectedBytes: fingerprint.bytes)
        }
        guard !verifiedInputs.isEmpty else { return }
        var verified = Set<String>()
        let request = BridgeRequest.verifyOriginal(lane.auth, items: verifiedInputs)
        do {
            let exit = try await verifier.run(request, runtime: runtime, workDirectory: model.paths.logs, log: model.paths.bridgeLog) { event in
                if case let .verified(id, mediaKey, sha256, bytes) = event,
                   let expected = verifiedInputs.first(where: { $0.id == id }),
                   expected.mediaKey == mediaKey, expected.expectedSHA256 == sha256, expected.expectedBytes == bytes {
                    verified.insert(id)
                }
            }
            guard exit == 0, verified.count == verifiedInputs.count else {
                model.log(.photos, "Original verification did not complete; source media was retained.", problem: true)
                return
            }
            // A new sign-in, Stop, or account transition invalidates a
            // confirmation even after Google replied. Check immediately
            // before the destructive request, on the main actor.
            guard phase == .running, self.reclaimGeneration == reclaimGeneration, isPrimary(lane),
                  model.credential(for: lane.account) == lane.auth, record(lane).accountEmail == accountEmail else {
                model.log(.photos, "Backup state changed while verifying; source media was retained.")
                return
            }
            let deleted = try await source.deleteVerified(verified)
            if deleted.count == verified.count {
                model.log(.photos, "Removed \(deleted.count) independently verified source item\(deleted.count == 1 ? "" : "s") from the connected device.")
            } else {
                model.log(.photos, "Some verified source media could not be removed; retained items remain on the device.", problem: true)
            }
        } catch {
            model.log(.photos, "Original verification or source removal failed; source media was retained.", problem: true)
        }
    }

    private static func fingerprint(of url: URL) throws -> SourceFingerprint {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var bytes: Int64 = 0
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            bytes += Int64(chunk.count)
        }
        guard bytes > 0 else { throw ConnectedDeviceSource.ImportError.missingOutput }
        return SourceFingerprint(sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined(), bytes: bytes)
    }

    /// Sends staged items to one account through its bridge until each is
    /// confirmed or has failed for this run: retryable failures go again
    /// after their backoff, a 429 holds this account's uploads (not the
    /// others') and refunds the attempt, and the staged files stay in place
    /// for every round.
    private func send(_ items: [BatchItem], lane: AccountLane, album: (id: String, title: String)?, category: EventCategory,
                      settings: BackupSettings) async -> Outcome {
        guard let runtime else { return .halt }
        let account = lane.account
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var pending = StagingWindow.largestFirst(items, size: \.size).map(\.id)
        var retryAt: Date?
        var progressed = false
        var exhausted: [String] = []
        // Later rounds carry only what the one before left: their share of
        // failures is not the level's (UploadSample.firstRound).
        var firstRound = true
        defer {
            // Counts only: a Messages id is a content hash, and Google's
            // words are in each row.
            if !exhausted.isEmpty {
                model.log(category, "\(exhausted.count) item\(exhausted.count == 1 ? "" : "s") failed after "
                                    + "\(lane.retries.policy.maxAttempts) attempts; Activity shows what Google said.", problem: true)
            }
        }

        while !pending.isEmpty {
            // Stop or pause while holding: nothing is in flight, and the items
            // stay un-uploaded rather than failed.
            if let outcome = await clearance(retryAt: retryAt, holding: pending.map { Self.row(account, $0) }, category: category,
                                             waiter: account) {
                return outcome == .nothing && progressed ? .progressed : outcome
            }
            retryAt = nil
            if category == .messages {
                let off = turnedOff(pending)
                if !off.isEmpty {
                    pending.removeAll(where: off.contains)
                    for id in off { update(Self.row(account, id)) { if !$0.status.isFinished { $0.status = .stopped } } }
                    if pending.isEmpty { break }
                }
            }
            holdAwake()

            // Resolved now, not at planning: an earlier batch of this run may
            // have just created the album.
            let state = record(lane)
            let target = album.flatMap { lane.failedAlbums.contains($0.id) ? nil : state.splittingAlbumTarget(for: $0.id, title: $0.title) }
            // Forced (no hash check) per account: Google lost this account's
            // copy, not necessarily another's.
            let bridgeItems = pending.compactMap { id in byID[id].map { item in
                BridgeItem(id: id, path: item.bridgeItem.path, filename: item.bridgeItem.filename,
                           force: state.forcedUploads?.contains(id) == true ? true : item.bridgeItem.force)
            } }
            let sending = Set(pending)
            var confirmed: [String] = []
            var answered = Set<String>()
            var failed: [(id: String, message: String, retryable: Bool?)] = []
            var fatal: (FatalKind, String)?
            var albumLimited = false
            var missingKeys: [String] = []
            var sample = UploadSample(bytes: 0, seconds: 0, items: 0, rateLimited: false, serverFailures: 0, requested: pending.count,
                                      firstRound: firstRound)
            let request = BridgeRequest.upload(lane.auth, items: bridgeItems, quality: settings.quality,
                                               threads: lane.parallelism.current, album: target)
            let sentAt = Date()
            // The request's album step runs after its uploads: the
            // parallelism controller is timed to the last item's answer.
            var uploadsEndedAt: Date?
            let exit: Int32
            #if DEBUG
            accountsSending += 1
            mostAccountsSendingForTesting = max(mostAccountsSendingForTesting, accountsSending)
            defer { accountsSending -= 1 }
            #endif
            do {
                exit = try await lane.bridge.run(request, runtime: runtime, workDirectory: model.paths.logs, log: model.paths.bridgeLog) { event in
                    switch event {
                    case let .progress(id?, phase, completed, total) where sending.contains(id):
                        let row = Self.row(account, id)
                        self.update(row) { $0.status = Self.status(for: phase, completed: completed, total: total, current: $0.status) }
                        if phase == .uploading { self.meter.sent(id: row, total: completed, at: Date()) }
                    case let .item(id, mediaKey, existing) where sending.contains(id) && !answered.contains(id):
                        answered.insert(id)
                        confirmed.append(id)
                        uploadsEndedAt = Date()
                        self.meter.finished(id: Self.row(account, id), at: Date())
                        if !existing {
                            sample.items += 1
                            sample.bytes += byID[id]?.size ?? 0
                        }
                        self.confirm(id, lane: lane, mediaKey: mediaKey, existing: existing, item: byID[id])
                    case let .itemFailed(id, message, retryable) where sending.contains(id) && !answered.contains(id):
                        answered.insert(id)
                        uploadsEndedAt = Date()
                        self.meter.finished(id: Self.row(account, id), at: Date())
                        failed.append((id, message, retryable))
                    case let .missingMedia(keys):
                        missingKeys += keys
                    case let .album(googleID, _, addedKeys):
                        if let album {
                            let added = addedKeys.map { self.record(lane).assets(confirmed, withMediaKeys: $0) } ?? confirmed
                            self.recordAlbum(album.id, googleAlbumID: googleID, added: added, lane: lane)
                        }
                    case let .albumFailed(message):
                        guard let album else { break }
                        if FailureClassifier.classify(message: message, bridgeRetryable: nil) == .rateLimited {
                            // Google refused the call or a later part of it:
                            // what went in is recorded above; hold, and the
                            // next pass adds the rest with an album step that
                            // waits for the hold (with its cap).
                            albumLimited = true
                        } else {
                            // The title stays out of lastError, which lands in
                            // the shareable report; the timeline names it.
                            lane.failedAlbums.insert(album.id)
                            self.lastError = "Backed up, but not added to a Google Photos album: \(message)"
                            self.logAlbumRefused(album.title, message, lane: lane)
                        }
                    case let .fatal(kind, message):
                        fatal = (kind, message)
                    default:
                        break
                    }
                }
            } catch {
                // Confirmations already read are on disk before the run ends.
                forgetMissing(missingKeys, among: confirmed, album: album?.id, lane: lane)
                save(lane)
                halt(lane, error.localizedDescription)
                markStopped(pending.map { Self.row(account, $0) })
                return .halt
            }
            forgetMissing(missingKeys, among: confirmed, album: album?.id, lane: lane)
            save(lane)
            if !confirmed.isEmpty { progressed = true }

            var next: [String] = []
            var limited = albumLimited
            for failure in failed {
                let kind = FailureClassifier.classify(message: failure.message, bridgeRetryable: failure.retryable)
                limited = limited || kind == .rateLimited
                if kind == .retryable { sample.serverFailures += 1 }
                if retryLater(failure.id, lane: lane, kind, message: failure.message, next: &next, retryAt: &retryAt) == false {
                    fail(failure.id, lane: lane, failure.message, retryable: kind != .permanent)
                    if kind != .permanent { exhausted.append(failure.id) }
                }
            }
            let unanswered = pending.filter { !answered.contains($0) }
            sample.seconds = (uploadsEndedAt ?? Date()).timeIntervalSince(sentAt)
            sample.rateLimited = limited || fatal?.0 == .rateLimit
            sample.includesStartUp = lane.bridge.lastRequestStartedBridge
            adjustParallelism(after: sample, lane: lane, category: category)
            firstRound = false

            if let (kind, message) = fatal {
                switch kind {
                case .rateLimit:
                    limited = true
                    for id in unanswered { _ = retryLater(id, lane: lane, .rateLimited, message: message, next: &next, retryAt: &retryAt) }
                case .network where phase != .stopping:
                    var spent: [String] = []
                    for id in unanswered where !retryLater(id, lane: lane, .retryable, message: message, next: &next, retryAt: &retryAt) {
                        spent.append(id)
                    }
                    if !spent.isEmpty {
                        // Attempts spent and Google still unreachable: this
                        // account's part ends as a run always has, and the
                        // next one tries again.
                        halt(lane, AppModel.describe(kind, message))
                        model.log(.network, AppModel.describe(kind, message), problem: true)
                        spent.forEach { fail($0, lane: lane, message, retryable: true) }
                        markStopped(next.map { Self.row(account, $0) })
                        return .halt
                    }
                default:
                    if phase != .stopping {
                        halt(lane, AppModel.describe(kind, message))
                        model.log(kind == .auth ? .account : category, AppModel.describe(kind, message), problem: true)
                    }
                    markStopped((unanswered + next).map { Self.row(account, $0) })
                    return .halt
                }
            } else if phase != .stopping, exit != 0 || !unanswered.isEmpty {
                let noAnswer = "No answer from the uploader"
                var gaveUp = false
                for id in unanswered where !retryLater(id, lane: lane, .retryable, message: noAnswer, next: &next, retryAt: &retryAt) {
                    fail(id, lane: lane, noAnswer, retryable: true)
                    exhausted.append(id)
                    gaveUp = true
                }
                if gaveUp || unanswered.isEmpty {
                    lastError = "The uploader stopped unexpectedly (exit \(exit)); see the log in Settings."
                }
            }

            if phase == .stopping {
                markStopped((unanswered + next).map { Self.row(account, $0) })
                return .halt
            }
            if limited {
                if holdForRateLimit(lane) {
                    endPart(lane, failing: Self.rateLimitGiveUp, category: .network, leaving: next.map { Self.row(account, $0) })
                    return .halt
                }
            } else if !confirmed.isEmpty {
                rateLimits.batchSucceeded(account)
            }
            pending = next
        }
        return progressed ? .progressed : .nothing
    }

    private static let rateLimitGiveUp = "\(EventPhrase.rateLimited) through \(RateLimiter.maximumHoldsPerRun) waits in a row, "
        + "so this run stopped; the next run tries again."

    /// One request measured; a step down is worth a line in the timeline,
    /// since it holds for the rest of the run or (automatically, after
    /// Google's trouble) until a level higher is tried again.
    private func adjustParallelism(after sample: UploadSample, lane: AccountLane, category: EventCategory) {
        let before = lane.parallelism.current
        lane.parallelism.measured(sample)
        if lane.parallelism.current < before, sample.rateLimited || sample.serverFailures > 0 {
            let until = lane.parallelism.mayRise ? "until a higher level is tried again" : "for the rest of this backup"
            model.log(category, "Uploads go \(lane.parallelism.summary) \(until)\(to(lane)).")
        }
    }

    /// nil when the batch may go. Otherwise what the caller returns: Stop or
    /// Pause ended the wait (rows left as stopped, not failed), or the wait
    /// gave up and the run fails.
    private func clearance(retryAt: Date?, holding rows: [String], category: EventCategory, waiter: String) async -> Outcome? {
        switch await waitUntilClear(retryAt: retryAt, waiter: waiter) {
        case .clear:
            return nil
        case .halted:
            markStopped(rows)
            return phase == .stopping ? .halt : .nothing
        case let .gaveUp(reason):
            lastError = reason
            model.log(category, reason, problem: true)
            if let lane = lane(waiter) { halt(lane, reason) }
            markStopped(rows)
            return .halt
        }
    }

    /// Ends one account's part as failed with `reason`; `rows` were not sent
    /// and stay un-uploaded (not failed), so the next run picks them up.
    private func endPart(_ lane: AccountLane, failing reason: String, category: EventCategory, leaving rows: [String]) {
        halt(lane, reason)
        model.log(category, reason, problem: true)
        markStopped(rows)
    }

    /// Queues `id` for another round if its failure allows one; false when
    /// it has failed for this run.
    private func retryLater(_ id: String, lane: AccountLane, _ kind: FailureClass, message: String,
                            next: inout [String], retryAt: inout Date?) -> Bool {
        let row = Self.row(lane.account, id)
        switch lane.retries.failed(id, as: kind) {
        case let .retry(after):
            let at = Date().addingTimeInterval(after)
            retryAt = max(retryAt ?? at, at)
            next.append(id)
            update(row) {
                $0.status = .waiting("Trying again (attempt \(lane.retries.attempts(for: id) + 1) of \(lane.retries.policy.maxAttempts))")
                $0.detail = message
            }
            return true
        case .waitForRateLimit:
            next.append(id)
            update(row) { $0.status = .waiting("Waiting: Google asked to slow down") }
            return true
        case .giveUp:
            return false
        }
    }

    /// Starts (or joins) Google's hold on the lane's account; true when this
    /// account's part has waited through its allowance of holds and should
    /// end instead.
    private func holdForRateLimit(_ lane: AccountLane) -> Bool {
        let previous = rateLimits[lane.account].holdUntil
        let until = rateLimits.hitLimit(lane.account, at: Date())
        if rateLimits.runShouldGiveUp(lane.account) { return true }
        if until != previous {
            let seconds = Int(until.timeIntervalSinceNow.rounded())
            model.log(.network, "\(EventPhrase.rateLimited); uploads wait \(seconds) s and then carry on\(to(lane)).")
        }
        return false
    }

    /// Google's hold the export waits for: only once every account still
    /// sending is held, since an export for one that is not feeds it.
    private func everyLaneRateHeld(at now: Date) -> Date? {
        rateLimits.everyHeld(lanes.filter { !$0.halted }.map(\.account), at: now)
    }

    private func addToAlbum(_ assetIDs: [String], albumID: String, albumTitle: String, lane: AccountLane) async -> Outcome {
        guard let runtime else { return .halt }
        var progressed = false
        while true {
            if let outcome = await clearance(retryAt: nil, holding: [], category: .photos, waiter: lane.account) { return outcome }
            // A conversation turned off during the wait gets no album and no
            // more members.
            if let key = MessagesChatBackup.chatKey(of: albumID), !model.settings.messagesChats.contains(key) {
                return progressed ? .progressed : .nothing
            }
            holdAwake()
            // Worked out again on every try: a call that stopped part-way has
            // already filed some of these, and found others gone.
            let state = record(lane)
            let filed = state.mirrors[albumID]?.addedAssetIDs ?? []
            let pending = assetIDs.filter { state.uploaded[$0] != nil && !filed.contains($0) }
            guard !pending.isEmpty else { return progressed ? .progressed : .nothing }
            let mediaKeys = pending.compactMap { state.uploaded[$0]?.mediaKey }
            let target = state.splittingAlbumTarget(for: albumID, title: albumTitle)
            var fatal: (FatalKind, String)?
            var missingKeys: [String] = []
            do {
                _ = try await lane.bridge.run(.addToAlbum(lane.auth, mediaKeys: mediaKeys, album: target), runtime: runtime,
                                              workDirectory: model.paths.logs, log: model.paths.bridgeLog) { event in
                    switch event {
                    case let .missingMedia(keys):
                        missingKeys += keys
                    case let .album(googleID, _, addedKeys):
                        let added = addedKeys.map { self.record(lane).assets(pending, withMediaKeys: $0) } ?? pending
                        self.recordAlbum(albumID, googleAlbumID: googleID, added: added, lane: lane)
                        progressed = progressed || !added.isEmpty
                    case let .fatal(kind, message):
                        fatal = (kind, message)
                    default:
                        break
                    }
                }
            } catch {
                forgetMissing(missingKeys, among: pending, album: albumID, lane: lane)
                save(lane)
                halt(lane, error.localizedDescription)
                return .halt
            }
            // Forgotten photos are planned for upload on the next pass, so a
            // call that only found dead keys still moved the run on.
            progressed = forgetMissing(missingKeys, among: pending, album: albumID, lane: lane) > 0 || progressed
            save(lane)
            guard let (kind, message) = fatal else { return progressed ? .progressed : .nothing }
            if phase == .stopping { return .halt }
            switch kind {
            case .rateLimit:
                // Google refused the call, or a later part of it: what went in
                // is recorded above, and the rest goes again once the hold is
                // over.
                if holdForRateLimit(lane) {
                    endPart(lane, failing: Self.rateLimitGiveUp, category: .network, leaving: [])
                    return .halt
                }
                continue
            case .auth, .network, .storageFull:
                halt(lane, AppModel.describe(kind, message))
                model.log(kind == .auth ? .account : .network, AppModel.describe(kind, message), problem: true)
                return .halt
            default:
                lane.failedAlbums.insert(albumID)
                if ChatItems.isChatAlbum(albumID) {
                    // Neither the conversation's name nor Google's words,
                    // which can quote it.
                    lastError = "Could not add photos to a conversation's Google Photos album."
                    model.log(.messages, "Google Photos refused to add photos to a conversation's album; nothing was sent again, "
                              + "and the next backup tries once more.", problem: true)
                } else {
                    lastError = "Could not add photos to a Google Photos album: \(message)"
                    logAlbumRefused(albumTitle, message, lane: lane)
                }
                return progressed ? .progressed : .nothing
            }
        }
    }

    // MARK: - Waiting

    private enum WaitResult: Equatable {
        case clear
        /// Stop or Pause ended the wait.
        case halted
        /// The run should end failed, for this reason.
        case gaveUp(String)
    }

    /// Holds before the next bridge run while a condition, Google's hold or
    /// a retry's backoff says so. Re-checks every second (conditions, Stop,
    /// Pause). A run someone started stops waiting for a missing network
    /// after two minutes. `waiter` is the account waiting (or the export).
    private func waitUntilClear(retryAt: Date?, waiter: String) async -> WaitResult {
        defer { endWait(for: waiter) }
        var offlineSince: Date?
        while !shouldHalt {
            let now = Date()
            let reason: WaitReason
            if let condition = holdingCondition() {
                reason = condition
                if reason == .offline {
                    let since = offlineSince ?? now
                    offlineSince = since
                    if ConditionsEvaluator.givesUpWaiting(for: reason, startedByPerson: overridesConditions, since: since, now: now) {
                        return .gaveUp("No network connection, so this backup stopped; it starts again when you ask or automatically later.")
                    }
                } else {
                    offlineSince = nil
                }
            } else if let until = waiter == Self.exportWaiter ? everyLaneRateHeld(at: now) : rateLimits.hold(waiter, at: now) {
                reason = .rateLimited(until: until)
            } else if let retryAt, retryAt > now {
                reason = .retrying(until: retryAt)
            } else {
                return .clear
            }
            enterWait(reason, for: waiter)
            let remaining = reason.until.map { $0.timeIntervalSince(now) } ?? 1
            try? await Task.sleep(for: .seconds(min(1, max(0.05, remaining))))
        }
        return .halted
    }

    /// Only having no network at all holds a run someone started; the
    /// "pause on..." settings hold automatic runs.
    private func holdingCondition() -> WaitReason? {
        guard let reason = model.conditions.blocking(for: model.settings) else { return nil }
        return overridesConditions && reason != .offline ? nil : reason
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

    private func endAllWaits() {
        waits = [:]
        showWaits()
    }

    /// The run waits once every account sending waits: one account backing
    /// off a retry while another uploads is still a running backup. The wait
    /// shown is a condition first (it holds them all), then Google's hold,
    /// then the retry due soonest.
    private func showWaits() {
        let shown: WaitReason? = waits.count >= max(1, workers) ? Self.leading(waits.values) : nil
        guard let shown else {
            if phase == .waiting { phase = .running }
            waitReason = nil
            waitingSince = nil
            if phase == .running { holdAwake() }
            return
        }
        if phase == .running { phase = .waiting }
        guard waitReason != shown else { return }
        if waitReason == nil {
            waitingSince = Date()
            allowSleep()
        }
        let wasCondition = waitReason.map { $0.until == nil } ?? false
        waitReason = shown
        if shown.until == nil, !wasCondition { model.log(.network, "Uploads held: \(shown.title.lowercased())") }
    }

    private static func leading(_ reasons: some Collection<WaitReason>) -> WaitReason? {
        if let condition = reasons.first(where: { $0.until == nil }) { return condition }
        if let hold = reasons.first(where: { if case .rateLimited = $0 { true } else { false } }) { return hold }
        return reasons.min { ($0.until ?? .distantPast) < ($1.until ?? .distantPast) }
    }

    // MARK: - Sleep

    /// Idle sleep would cut an upload off mid-file; the Mac may sleep again
    /// while the run waits and once it ends.
    private func holdAwake() {
        guard sleepActivity == nil else { return }
        sleepActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .suddenTerminationDisabled, .automaticTerminationDisabled],
            reason: "Backing up to Google Photos")
    }

    private func allowSleep() {
        guard let activity = sleepActivity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        sleepActivity = nil
    }

    // MARK: - Records

    /// The lane's account's record, with the shared selection.
    private func record(_ lane: AccountLane) -> BackupState {
        model.record(of: lane.account) ?? BackupState()
    }

    /// Changes the lane's account's record in memory; save(_:) writes it.
    @discardableResult
    private func change<T>(_ lane: AccountLane, _ body: (inout BackupState) -> T) -> T? {
        model.modifyRecord(of: lane.account, body)
    }

    private func save(_ lane: AccountLane) {
        model.saveRecord(of: lane.account)
    }

    // MARK: - Activity rows

    private static func status(for phase: UploadPhase, completed: Int64, total: Int64, current: ActivityItem.Status) -> ActivityItem.Status {
        switch phase {
        case .hashing: .hashing
        case .checking: .checking
        case .uploading: .uploading(total > 0 ? Double(completed) / Double(total) : 0)
        case .finalizing: .finalizing
        // complete, skipped and error are settled by the item events.
        default: current
        }
    }

    private func confirm(_ id: String, lane: AccountLane, mediaKey: String, existing: Bool, item: BatchItem?) {
        change(lane) { $0.recordUpload(assetID: id, mediaKey: mediaKey, existing: existing, stamp: item?.stamp, sha1: item?.sha1) }
        if isPrimary(lane), let file = pickedFiles.removeValue(forKey: id) { PickedFile.discard(file) }
        // A confirmation overrides an earlier failure of the same item.
        lane.tally.confirmed(id, existing: existing, bytes: item?.size ?? 0)
        syncRunCounts(lane)
        let row = Self.row(lane.account, id)
        failures[row] = nil
        lane.failedAssets.remove(id)
        update(row) {
            $0.status = existing ? .existing : .uploaded
            $0.detail = nil
            $0.retryable = nil
        }
    }

    private func show(_ row: String, account: String?, filename: String, status: ActivityItem.Status) {
        activity.removeAll { $0.id == row }
        activity.insert(ActivityItem(id: row, filename: filename, size: nil, status: status, account: account), at: 0)
        if activity.count > Self.activityLimit { activity.removeLast(activity.count - Self.activityLimit) }
    }

    private func update(_ row: String, _ change: (inout ActivityItem) -> Void) {
        guard let index = activity.firstIndex(where: { $0.id == row }) else { return }
        change(&activity[index])
    }

    /// An album call found these keys gone from Google Photos (measured
    /// 2026-10-27: 1 of 72 sampled keys a day after upload): forget those
    /// uploads so the photos go up again, without the hash check. A photo this
    /// run already sent waits for the next backup, since the planner never
    /// sends an asset twice in a run. Returns how many uploads were forgotten.
    @discardableResult
    private func forgetMissing(_ keys: [String], among assetIDs: [String], album albumID: String?, lane: AccountLane) -> Int {
        guard !keys.isEmpty else { return 0 }
        let forgotten = change(lane) { $0.forgetUploads(withMediaKeys: keys, among: assetIDs, reportedBy: albumID) } ?? []
        guard !forgotten.isEmpty else { return 0 }
        let later = forgotten.filter { lane.tally.confirmedIDs.contains($0) }.count
        let now = forgotten.count - later
        var parts: [String] = []
        if now > 0 { parts.append("\(now) uploading again now") }
        if later > 0 { parts.append("\(later) on the next backup") }
        model.log(.photos, "Google Photos no longer had \(forgotten.count) backed-up \(forgotten.count == 1 ? "photo" : "photos")\(to(lane)): "
                  + parts.joined(separator: ", ") + ".")
        return forgotten.count
    }

    /// Picker files are hidden photos: keep one only while its pick is still
    /// queued or waiting in Activity for Retry.
    private func discardPickedFiles() {
        let failedPicks = Set(failures.compactMap { row, failure in
            if case .picked = failure.source { Self.assetID(ofRow: row) } else { nil }
        })
        for (id, url) in pickedFiles where !picked.contains(id) && !failedPicks.contains(id) {
            PickedFile.discard(url)
            pickedFiles[id] = nil
        }
    }

    /// The item has failed for this account's part of the run; Retry or the
    /// next run releases it.
    private func fail(_ id: String, lane: AccountLane, _ message: String, retryable: Bool) {
        lane.failedAssets.insert(id)
        let row = Self.row(lane.account, id)
        // Done for this account, even in a batch exported ahead: Retry may take it now.
        inFlight.remove(row)
        lane.tally.failed(id)
        syncRunCounts(lane)
        if id.hasPrefix("messages:") {
            if let item = messages.first(where: { $0.id == id }) { failures[row] = Failure(source: .messages(item), account: lane.account) }
        } else if id.hasPrefix("device:") {
            if let item = deviceItems.first(where: { $0.id == id }) { failures[row] = Failure(source: .device(item), account: lane.account) }
        } else {
            failures[row] = Failure(source: isPrimary(lane) && picked.contains(id) ? .picked : .asset, account: lane.account)
        }
        let firstLine = message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? message
        let label = firstLine.count > Self.labelLimit ? String(firstLine.prefix(Self.labelLimit - 3)) + "..." : firstLine
        if !activity.contains(where: { $0.id == row }) { show(row, account: lane.account, filename: "Photo", status: .failed(label)) }
        update(row) {
            $0.status = .failed(label)
            $0.detail = message
            $0.retryable = retryable
        }
    }

    private func markStopped(_ rows: [String]) {
        for row in rows { update(row) { $0.status = .stopped } }
    }
}
