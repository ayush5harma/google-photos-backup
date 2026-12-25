import Combine
import Foundation
import Observation

/// What the controller needs from the app: accounts, their credentials, the
/// saved reference choice, the upload parallelism, whether a backup runs and
/// the timeline. The Mac and iOS app models are the real hosts; tests pass a
/// stand-in so no keychain or support folder is touched.
@MainActor
public protocol ReplicateHost: AnyObject {
    /// Signed in, not removed, in run order.
    var replicateAccounts: [BackupAccount] { get }
    /// The accounts that have a credential in the keychain (cached by the model).
    var replicateCredentialAccounts: Set<String> { get }
    func replicateCredential(for id: String) -> String?
    var replicateReferenceChoice: String? { get set }
    /// "Back up to": under chosen accounts, an unticked one is not a target.
    var replicateBackupChoice: AccountsChoice { get }
    /// Accounts whose "Replicate to this account" switch is off.
    var replicateTargetsOff: Set<String> { get set }
    /// Downloads and uploads at once in `replicate-apply`.
    var replicateThreads: Int { get }
    /// What holds the accounts at the moment, as a noun phrase ("A backup", "An
    /// iCloud import", "A Messages scan"); nil when nothing does. Replicate
    /// waits for it, and none of them starts while Replicate runs.
    var replicateBusyWith: String? { get }
    func log(_ category: EventCategory, _ message: String, problem: Bool)
    /// How much `replicate-apply` may keep on disk between download and
    /// upload; a single larger file still goes, alone.
    var replicateMaxTempBytes: Int64 { get }
    /// A preview or a run has just started or ended: a phone keeps its screen
    /// awake between the two.
    func replicateRunningChanged()
}

extension ReplicateHost {
    public var replicateMaxTempBytes: Int64 { 2_147_483_648 }
    public func replicateRunningChanged() {}
}

/// One bridge request at a time, its events handed over in order; the
/// controller's only door to the uploader, so a test can stand in for it.
@MainActor
public protocol ReplicateBridge: AnyObject {
    func run(_ request: BridgeRequest, onEvent: (BridgeEvent) -> Void) async throws -> Int32
    /// SIGTERM: the bridge treats it as a stop and ends the request cleanly.
    func terminate()
}

/// What the preview found for one target.
public struct ReplicateTargetPlan: Equatable, Sendable {
    public var summary: ReplicatePlanSummary
    public var skipped: ReplicatePlanSkipped
    /// Raised by the bridge: the reference read looks incomplete, or the
    /// removals are a large share of the target. Shown before anything else.
    public var alarm: Bool
    public var removals: ReplicateRemovals
    /// The plan file could not be read, so the removals cannot be listed by
    /// name; none is ever applied that the owner has not seen listed.
    public var removalsUnlisted = false
    /// What the planner held back on purpose, and why.
    public var held = ReplicatePlanHeld()
    /// The albums the plan creates or fills, by title, read from the plan file.
    public var albums: [ReplicatePlanAlbum] = []
    public var albumsUnlisted = false

    public var albumsToCreate: [ReplicatePlanAlbum] { albums.filter { $0.creates && $0.held == nil } }
    /// Existing albums an earlier Replicate paired with the reference's: filled
    /// without asking, since the pairing was the owner's earlier decision.
    public var albumsPaired: [ReplicatePlanAlbum] { albums.filter { !$0.creates && $0.held == nil && $0.matched != .title } }
    /// Existing albums matched by title alone: nothing is added to them
    /// unless the owner confirms this list for this account and this run.
    public var albumsTitleMatched: [ReplicatePlanAlbum] { albums.filter { !$0.creates && $0.held == nil && $0.matched == .title } }
    /// Every album the planner held back, whatever the reason.
    public var albumsHeld: [ReplicatePlanAlbum] { albums.filter { $0.held != nil } }
    /// Albums left alone because they hold other people's photos, so they are shared.
    public var albumsHeldShared: [ReplicatePlanAlbum] { albums.filter { $0.held == .targetShared } }
    /// Reference albums not created because an album without a title on the target may be the same one.
    public var albumsHeldUntitled: [ReplicatePlanAlbum] { albums.filter { $0.held == .targetUntitled } }
    /// Held for a reason a newer bridge sent: still held, and said so, never read as free to create or fill.
    public var albumsHeldUnknown: [ReplicatePlanAlbum] { albums.filter { $0.held == .other } }
    public var albumsToFill: [ReplicatePlanAlbum] { albumsPaired + albumsTitleMatched }
    /// What a confirmation covers: ids, never titles, since two albums may share one.
    public var titleMatchedIDs: Set<String> { Set(albumsTitleMatched.compactMap(\.target)) }

    /// Items the warning sheet lists, and the number a confirmation covers.
    public var removalCount: Int { removalsUnlisted ? 0 : removals.trash.count }
    public var hasWork: Bool { !summary.isEmpty }

    public init(summary: ReplicatePlanSummary, skipped: ReplicatePlanSkipped, alarm: Bool, removals: ReplicateRemovals, removalsUnlisted: Bool = false, held: ReplicatePlanHeld = ReplicatePlanHeld(), albums: [ReplicatePlanAlbum] = [], albumsUnlisted: Bool = false) {
        self.summary = summary
        self.skipped = skipped
        self.alarm = alarm
        self.removals = removals
        self.removalsUnlisted = removalsUnlisted
        self.held = held
        self.albums = albums
        self.albumsUnlisted = albumsUnlisted
    }
}

public struct ReplicateFailedItem: Equatable, Sendable {
    public var name: String
    public var message: String

    public init(name: String, message: String) {
        self.name = name
        self.message = message
    }
}

/// An album the bridge could not fill and went on without. The title is the
/// owner's own text: on the page, never in the timeline.
public struct ReplicateFailedAlbum: Equatable, Sendable {
    public var title: String
    public var message: String

    public init(title: String, message: String) {
        self.title = title
        self.message = message
    }
}

public struct ReplicateTargetResult: Equatable, Sendable {
    public var totals = ReplicateTotals()
    /// What a fresh read and plan still find to do; nil if that read failed.
    public var left: ReplicatePlanSummary?
    /// What the target charges for the items this run copied; nil if unread.
    public var charge: ReplicateCharge?
    public var failures: [ReplicateFailedItem] = []
    public var failedAlbums: [ReplicateFailedAlbum] = []
    public var removalsConfirmed = false
    /// The owner confirmed this target's removals, but after a rate-limit
    /// retry the new plan listed something they had not seen, so the target
    /// went on without removals.
    public var confirmationLapsed = false
    /// The owner confirmed this target's albums matched by title, so they were filled.
    public var titleFillsConfirmed = false
    /// Confirmed, but after a rate-limit retry the new plan matched an album
    /// the owner had not seen, so the target went on without title fills.
    public var titleFillsLapsed = false
    /// A try ended without `replicate_done` (a rate-limit hold or a failure), so
    /// some counts come from the events it sent and may be short: the read-back
    /// plan is the truth about what is left.
    public var countsAreLowerBound = false
    /// The account stopped being a target while the run was going (unticked in
    /// "Back up to", the choice of accounts changed, signed out): it was not
    /// touched from then on, and what was done before is counted above.
    public var leftOutDuringRun = false

    /// A count as it may be said, on the card and in the timeline: one that
    /// may be short is never a bare number, and a bare 0 least of all.
    public func countText(_ value: Int) -> String {
        guard countsAreLowerBound else { return value.formatted() }
        return value > 0 ? "at least \(value.formatted())" : "not known"
    }

    /// Some try was sent with removals (a confirmation that lapsed on a retry
    /// had gone with the first), so there is a trash count to speak of.
    public var removalsSent: Bool { removalsConfirmed || confirmationLapsed || totals.trashed > 0 }

    public init(totals: ReplicateTotals = ReplicateTotals(), left: ReplicatePlanSummary? = nil, charge: ReplicateCharge? = nil, failures: [ReplicateFailedItem] = [], failedAlbums: [ReplicateFailedAlbum] = [], removalsConfirmed: Bool = false, confirmationLapsed: Bool = false, titleFillsConfirmed: Bool = false, titleFillsLapsed: Bool = false, countsAreLowerBound: Bool = false, leftOutDuringRun: Bool = false) {
        self.totals = totals
        self.left = left
        self.charge = charge
        self.failures = failures
        self.failedAlbums = failedAlbums
        self.removalsConfirmed = removalsConfirmed
        self.confirmationLapsed = confirmationLapsed
        self.titleFillsConfirmed = titleFillsConfirmed
        self.titleFillsLapsed = titleFillsLapsed
        self.countsAreLowerBound = countsAreLowerBound
        self.leftOutDuringRun = leftOutDuringRun
    }
}

/// Google asked the app to slow down: the run waits, then reads the target
/// again and carries on with fewer threads.
public struct ReplicateHold: Equatable, Sendable {
    public var until: Date
    public var retry: Int
    public var of: Int
    /// The width the next try runs with.
    public var threads: Int

    public init(until: Date, retry: Int, of: Int, threads: Int) {
        self.until = until
        self.retry = retry
        self.of = of
        self.threads = threads
    }
}

public struct ReplicateReadProgress: Equatable, Sendable {
    public enum Step: Equatable, Sendable { case reading, planning }
    public var step: Step
    public var account: String
    public var isReference: Bool
    /// Position among the reads (or plans) of this preview.
    public var index: Int
    public var count: Int
    public var pages = 0
    public var items = 0
    /// Google's 429 on a read: the same wait as during the apply, shown the same way.
    public var hold: ReplicateHold?

    public init(step: Step, account: String, isReference: Bool, index: Int, count: Int, pages: Int = 0, items: Int = 0, hold: ReplicateHold? = nil) {
        self.step = step
        self.account = account
        self.isReference = isReference
        self.index = index
        self.count = count
        self.pages = pages
        self.items = items
        self.hold = hold
    }
}

public struct ReplicateApplyProgress: Equatable, Sendable {
    public var account: String
    public var index: Int
    public var count: Int
    public var phase: ReplicatePhase = .copy
    public var done: Int64 = 0
    public var total: Int64 = 0
    public var bytesDown: Int64 = 0
    public var bytesUp: Int64 = 0
    public var rateDown: String?
    public var rateUp: String?
    /// Downloads and uploads at once in the try now running.
    public var threads = 0
    public var hold: ReplicateHold?
    /// After the copy: the target is read again and planned once more.
    public var verifying = false

    public init(account: String, index: Int, count: Int, phase: ReplicatePhase = .copy, done: Int64 = 0, total: Int64 = 0, bytesDown: Int64 = 0, bytesUp: Int64 = 0, rateDown: String? = nil, rateUp: String? = nil, threads: Int = 0, hold: ReplicateHold? = nil, verifying: Bool = false) {
        self.account = account
        self.index = index
        self.count = count
        self.phase = phase
        self.done = done
        self.total = total
        self.bytesDown = bytesDown
        self.bytesUp = bytesUp
        self.rateDown = rateDown
        self.rateUp = rateUp
        self.threads = threads
        self.hold = hold
        self.verifying = verifying
    }
}

/// Replicate (docs/REPLICATE.md): brings every other signed-in account in
/// line with one reference account. Preview reads and plans; Replicate applies
/// one target at a time, then reads the target again to say what is left and
/// what the copied items cost in storage. The same shape as ICloudSource and
/// MessagesArchiveController: one object the section reads.
@MainActor
@Observable
public final class ReplicateController {
    public private(set) var state = ReplicateRunState() {
        didSet { if oldValue.isRunning != state.isRunning { host.replicateRunningChanged() } }
    }
    public private(set) var plans: [String: ReplicateTargetPlan] = [:]
    public private(set) var results: [String: ReplicateTargetResult] = [:]
    /// What each account's read found, by account id.
    public private(set) var reads: [String: SnapshotReport] = [:]
    public private(set) var reading: ReplicateReadProgress?
    public private(set) var applying: ReplicateApplyProgress?
    /// Why the last run did not go through, in words for the page.
    public private(set) var notice: String?
    public var scopes = ReplicateScopes()

    @ObservationIgnored private unowned let host: any ReplicateHost
    @ObservationIgnored private let store: ReplicateStore
    @ObservationIgnored private let bridge: any ReplicateBridge
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: @MainActor (TimeInterval) async -> Void
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var meter = ReplicateRateMeter()
    /// Failed items kept for the page; a run of many thousands lists the first.
    private static let failureListLimit = 200
    private static let failedAlbumListLimit = 100
    /// Rate-limit holds one target may sit through before the run fails.
    public static let rateLimitRetries = 3

    @ObservationIgnored private var accountWrites: AnyCancellable?

    /// `now` and `sleep` are the clock a rate-limit hold waits on; a test moves
    /// them instead of waiting a minute.
    public init(host: any ReplicateHost, store: ReplicateStore, bridge: any ReplicateBridge, now: @escaping () -> Date = Date.init,
         sleep: @escaping @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.host = host
        self.store = store
        self.bridge = bridge
        self.now = now
        self.sleep = sleep
        // Posted on the main actor by the code about to write, and delivered
        // before it does.
        accountWrites = NotificationCenter.default.publisher(for: AccountWrites.starting)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.accountWriteStarting() } }
    }

    // MARK: - What the page reads

    public var isRunning: Bool { state.isRunning }

    public var eligibility: ReplicateEligibility.Result {
        ReplicateEligibility.evaluate(accounts: host.replicateAccounts, credentials: host.replicateCredentialAccounts,
                                      chosen: host.replicateReferenceChoice, backupChoice: host.replicateBackupChoice,
                                      switchedOff: host.replicateTargetsOff)
    }

    /// The "Replicate to this account" switch. Not while running: a run holds
    /// the targets it began with.
    public func setTarget(_ id: String, on: Bool) {
        guard !isRunning else { return }
        if on { host.replicateTargetsOff.remove(id) } else { host.replicateTargetsOff.insert(id) }
    }

    public func isTargetOn(_ id: String) -> Bool { !host.replicateTargetsOff.contains(id) }

    public var accounts: [BackupAccount] { host.replicateAccounts }

    /// Why Replicate cannot start now, in words for the page; nil when it can.
    public var busyNotice: String? { host.replicateBusyWith.map { "\($0) is running. Replicate can start when it ends." } }

    public var canPreview: Bool {
        state.canPreview && host.replicateBusyWith == nil && eligibility.blocked == nil
    }

    /// A sheet's confirming action is heard only while the previewed plan is on screen.
    public var canConfirm: Bool { state.phase == .planned }

    public var canReplicate: Bool {
        state.canApply && host.replicateBusyWith == nil && eligibility.targets.contains { plans[$0.id]?.hasWork == true }
    }

    public func title(of id: String) -> String {
        host.replicateAccounts.first { $0.id == id }?.title ?? "Google account"
    }

    // MARK: - Choosing

    /// The account the others follow, remembered across launches. Not while
    /// running; a plan made for another reference is dropped.
    public func chooseReference(_ id: String) {
        guard !isRunning, host.replicateAccounts.contains(where: { $0.id == id }) else { return }
        guard host.replicateReferenceChoice != id else { return }
        host.replicateReferenceChoice = id
        discardPlan()
    }

    /// The warning sheet's confirming action: this target's removals run.
    public func confirmRemovals(for target: String) {
        guard plans[target]?.removalsUnlisted == false else { return }
        state.confirmRemovals(target: target)
    }

    public func withdrawRemovals(for target: String) {
        state.withdrawConfirmation(target: target)
    }

    public func removalsConfirmed(for target: String) -> Bool { state.confirmsRemovals(for: target) }

    /// The albums sheet's confirming action: this target's albums matched by
    /// title are filled in this run. Never when the plan file could not be read,
    /// since then no title was listed.
    public func confirmTitleFills(for target: String) {
        guard plans[target]?.albumsUnlisted == false else { return }
        state.confirmTitleFills(target: target)
    }

    public func withdrawTitleFills(for target: String) {
        state.withdrawTitleFills(target: target)
    }

    public func titleFillsConfirmed(for target: String) -> Bool { state.confirmsTitleFills(for: target) }

    private func discardPlan() {
        plans = [:]
        results = [:]
        reads = [:]
        notice = nil
        state.reset()
        store.finishRun()
    }

    /// A backup, an import or a Messages upload is about to change an account
    /// (`AccountWrites`), and `replicate-apply` compares a plan only with the
    /// snapshot files it was made from: a plan kept past such a write can
    /// create a second album of a title the run just made. A run that finds
    /// nothing to write says nothing, so it leaves a review alone.
    public func accountWriteStarting() {
        guard state.phase == .planned else { return }
        discardPlan()
        notice = "A backup ran since the preview. Preview again."
    }

    // MARK: - Preview

    public func preview() {
        guard task == nil, state.canPreview else { return }
        if let busy = busyNotice {
            notice = busy
            return
        }
        let eligibility = self.eligibility
        guard eligibility.blocked == nil, let reference = eligibility.reference,
              let referenceAuth = host.replicateCredential(for: reference.id) else {
            notice = eligibility.blocked?.text ?? "Sign in again in Settings > Account."
            return
        }
        var targets: [Party] = []
        for account in eligibility.targets {
            guard let auth = host.replicateCredential(for: account.id) else { continue }
            targets.append(Party(id: account.id, title: account.title, mask: Self.mask(account), auth: auth))
        }
        guard !targets.isEmpty else {
            notice = ReplicateEligibility.Blocked.noTarget.text
            return
        }
        let job = Job(reference: Party(id: reference.id, title: reference.title, mask: Self.mask(reference), auth: referenceAuth), targets: targets)
        stopRequested = false
        notice = nil
        plans = [:]
        results = [:]
        reads = [:]
        applying = nil
        guard state.beginReading() else { return }
        task = Task { [weak self] in
            await self?.runPreview(job)
            self?.task = nil
        }
    }

    private struct Party {
        let id: String
        let title: String
        /// The address as the timeline may carry it.
        let mask: String
        let auth: String
    }

    private struct Job {
        let reference: Party
        let targets: [Party]
    }

    private func runPreview(_ job: Job) async {
        store.finishRun()
        do {
            try store.prepare()
        } catch {
            return end(.message("Replicate could not prepare its folder: \(error.localizedDescription)"))
        }
        host.log(.replicate, "Replicate preview started: reference \(job.reference.mask), \(job.targets.count) target\(job.targets.count == 1 ? "" : "s")", problem: false)

        let parties = [job.reference] + job.targets
        for (offset, party) in parties.enumerated() {
            if stopRequested { return end(.stopped) }
            reading = ReplicateReadProgress(step: .reading, account: party.title, isReference: offset == 0, index: offset + 1, count: parties.count)
            var report: SnapshotReport?
            let outcome = await executeHolding(.snapshot(party.auth, out: store.snapshotURL(account: party.id)), mask: party.mask) { event in
                switch event {
                case let .snapshotProgress(pages, items):
                    reading?.pages = pages
                    reading?.items = items
                case let .snapshot(found):
                    report = found
                default:
                    break
                }
            }
            if let failure = failure(of: outcome, needing: report) { return end(failure) }
            if let report {
                reads[party.id] = report
                if !report.complete {
                    host.log(.replicate, "Replicate read of \(party.mask) was incomplete; its removal list is marked for a close look", problem: false)
                }
            }
        }

        for (offset, party) in job.targets.enumerated() {
            if stopRequested { return end(.stopped) }
            reading = ReplicateReadProgress(step: .planning, account: party.title, isReference: false, index: offset + 1, count: job.targets.count)
            guard let plan = await planTarget(job, party) else { return }
            if stopRequested { return end(.stopped) }
            plans[party.id] = plan
            host.log(.replicate, "Replicate planned \(party.mask): \(plan.summary.copy) to copy, \(plan.summary.trash) removal\(plan.summary.trash == 1 ? "" : "s")"
                + (plan.alarm ? ", alarm raised" : "")
                + (plan.held.removals != nil ? ", removals held back" : "") + (plan.held.albumCreate != nil ? ", album creation held back" : "")
                + Self.heldAlbumsNote(shared: plan.albumsHeldShared.count, untitled: plan.albumsHeldUntitled.count, unknown: plan.albumsHeldUnknown.count)
                + (plan.titleMatchedIDs.isEmpty ? "" : ", \(plan.titleMatchedIDs.count) matched by title awaiting confirmation"),
                     problem: false)
        }
        reading = nil
        state.planned(removals: plans.mapValues(\.removalCount), titleFills: plans.mapValues(\.titleMatchedIDs))
        host.log(.replicate, "Replicate preview finished", problem: false)
    }

    /// Counts only: the titles are the owner's own text and stay on the page.
    public static func heldAlbumsNote(shared: Int, untitled: Int, unknown: Int) -> String {
        func albums(_ count: Int) -> String { "\(count) album\(count == 1 ? "" : "s")" }
        var parts: [String] = []
        if shared > 0 { parts.append("\(shared) shared album\(shared == 1 ? "" : "s") left alone") }
        if untitled > 0 { parts.append("\(albums(untitled)) not created because an untitled album may be the same one") }
        if unknown > 0 { parts.append("\(albums(unknown)) held for a reason this version does not know") }
        return parts.isEmpty ? "" : ", " + parts.joined(separator: ", ")
    }

    // MARK: - Replicate

    public func replicate() {
        guard task == nil, state.canApply else { return }
        if let busy = busyNotice {
            notice = busy
            return
        }
        let eligibility = self.eligibility
        guard let reference = eligibility.reference, let referenceAuth = host.replicateCredential(for: reference.id) else {
            notice = "The reference account's sign-in is missing. Sign in again in Settings > Account."
            return
        }
        // Targets in the order of the page, those whose plan has work; the
        // credentials are read now and held only for this run.
        var targets: [Party] = []
        for account in eligibility.targets where plans[account.id]?.hasWork == true {
            guard let auth = host.replicateCredential(for: account.id) else {
                notice = "\(account.title) has no sign-in any more. Preview again after signing in."
                return
            }
            targets.append(Party(id: account.id, title: account.title, mask: Self.mask(account), auth: auth))
        }
        guard !targets.isEmpty else { return }
        let job = Job(reference: Party(id: reference.id, title: reference.title, mask: Self.mask(reference), auth: referenceAuth), targets: targets)
        // What each confirmation covers is settled now: later changes to the
        // page cannot reach a run that has begun.
        let confirmations = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, state.confirmsRemovals(for: $0.id)) })
        let titleConfirmations = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, state.confirmsTitleFills(for: $0.id)) })
        let threads = host.replicateThreads
        let maxTemp = host.replicateMaxTempBytes
        stopRequested = false
        notice = nil
        results = [:]
        guard state.beginApplying() else { return }
        task = Task { [weak self] in
            await self?.runApply(job, confirmations: confirmations, titleConfirmations: titleConfirmations, threads: threads, maxTemp: maxTemp)
            self?.task = nil
        }
    }

    private func runApply(_ job: Job, confirmations: [String: Bool], titleConfirmations: [String: Bool], threads: Int, maxTemp: Int64) async {
        host.log(.replicate, "Replicate started: reference \(job.reference.mask), \(job.targets.count) target\(job.targets.count == 1 ? "" : "s"), \(threads) at a time", problem: false)
        var copied: [String: Set<String>] = [:]
        // Copies `replicate_done` counts and no `replicate_item` named: their
        // charge cannot be looked up, so they are never read as free.
        var unnamed: [String: Int] = [:]
        for (offset, party) in job.targets.enumerated() {
            if stopRequested { return end(.stopped) }
            // Settings can change while a run goes: a target that is no longer one
            // (unticked, left out, signed out) is not filled, and the Settings change
            // is not refused.
            guard stillATarget(party.id) else {
                var skipped = ReplicateTargetResult()
                skipped.leftOutDuringRun = true
                results[party.id] = skipped
                host.log(.replicate, "Replicate to \(party.mask): left out during the run, so it was not changed", problem: false)
                continue
            }
            applying = ReplicateApplyProgress(account: party.title, index: offset + 1, count: job.targets.count, threads: threads)
            meter.reset()
            var confirm = confirmations[party.id] ?? false
            // What the owner saw and confirmed, by content key; a new plan may
            // only trash a subset of it.
            let confirmedTrash = Set(plans[party.id]?.removals.trash.map(\.dedup) ?? [])
            var lapsed = false
            // Albums matched by title are filled only for a target whose owner confirmed that list.
            var allowTitleFills = titleConfirmations[party.id] ?? false
            var titleLapsed = false
            var width = threads
            var limiter = RateLimiter()
            var retries = 0
            var uploaded = Set<String>()
            // Everything the tries that ended in a hold did, so a retry adds to the
            // counts instead of replacing them.
            var carried = ReplicateTotals()
            var lowerBound = false
            var nothingLeft = false
            var attempt = ReplicateTotals()
            var result = ReplicateTargetResult()
            var done: ReplicateTotals?
            var outcome = Outcome.ok
            var leftOut = false
            // What this target did so far, kept for the page whichever way the loop ends.
            func record() {
                result.totals = carried
                if !nothingLeft { result.totals.add(done ?? attempt) }
                result.countsAreLowerBound = lowerBound
                result.leftOutDuringRun = leftOut
                results[party.id] = result
            }
            while true {
                // Failures and failed albums belong to the try that reported them:
                // the next plan lists them again.
                result = ReplicateTargetResult(removalsConfirmed: confirm, confirmationLapsed: lapsed,
                                               titleFillsConfirmed: allowTitleFills, titleFillsLapsed: titleLapsed)
                done = nil
                attempt = ReplicateTotals()
                let request = BridgeRequest.replicateApply(party.auth, sourceAuthData: job.reference.auth, plan: store.planURL(target: party.id),
                                                           source: store.snapshotURL(account: job.reference.id), target: store.snapshotURL(account: party.id),
                                                           ledger: store.ledgerURL(reference: job.reference.id, target: party.id),
                                                           workDir: store.workDirectory, threads: width, confirmRemovals: confirm,
                                                           allowTitleFills: allowTitleFills, maxTempBytes: maxTemp)
                outcome = await execute(request) { event in
                    switch event {
                    case let .replicateProgress(phase, doneCount, total, down, up):
                        meter.record(down: down, up: up, at: now())
                        applying?.phase = phase
                        applying?.done = doneCount
                        applying?.total = total
                        applying?.bytesDown = down
                        applying?.bytesUp = up
                        applying?.rateDown = meter.downDescription
                        applying?.rateUp = meter.upDescription
                    case let .replicateItem(dedup, _, existing):
                        if existing {
                            attempt.existing += 1
                        } else {
                            attempt.copied += 1
                            uploaded.insert(dedup)
                        }
                    case let .replicateAlbum(_, _, _, created, added, adopted, _, _):
                        if created { attempt.albumsCreated += 1 } else if added > 0 { attempt.albumsFilled += 1 }
                        attempt.albumAdds += added
                        if adopted { attempt.albumsAdopted += 1 }
                    case let .replicateFlagFailed(_, _, count, _, _):
                        attempt.flagsFailed += count
                    case let .replicateItemFailed(_, name, message, _):
                        attempt.failed += 1
                        if result.failures.count < Self.failureListLimit {
                            result.failures.append(ReplicateFailedItem(name: name ?? "A file", message: message))
                        }
                    case let .replicateAlbumFailed(_, title, message, _):
                        attempt.albumsFailed += 1
                        if result.failedAlbums.count < Self.failedAlbumListLimit {
                            result.failedAlbums.append(ReplicateFailedAlbum(title: title ?? "An album", message: message))
                        }
                    case let .replicateDone(totals):
                        done = totals
                    default:
                        break
                    }
                }
                unnamed[party.id, default: 0] += max(0, (done?.copied ?? 0) - attempt.copied)
                // A bridge sends `replicate_done` only when it finishes; a try that
                // ended any other way is counted from what it reported as it went.
                if done == nil { lowerBound = true }
                // The app's own 429 rule (RateLimiter): hold, then go on more gently.
                guard outcome == .rateLimited, retries < Self.rateLimitRetries else { break }
                retries += 1
                carried.add(done ?? attempt)
                attempt = ReplicateTotals()
                done = nil
                width = max(1, width / 2)
                let until = limiter.hitLimit(at: now())
                host.log(.replicate, "Replicate to \(party.mask): Google asked to slow down; waiting \(Int(until.timeIntervalSince(now()))) s, then reading the account again and trying with \(width) at a time (retry \(retries) of \(Self.rateLimitRetries))",
                         problem: false)
                applying?.hold = ReplicateHold(until: until, retry: retries, of: Self.rateLimitRetries, threads: width)
                await wait(until: until)
                if stopRequested { record(); return end(.stopped) }
                if !stillATarget(party.id) {
                    leftOut = true
                    nothingLeft = true
                    outcome = .ok
                    host.log(.replicate, "Replicate to \(party.mask): left out during the run, so it is not tried again", problem: false)
                    break
                }
                applying = ReplicateApplyProgress(account: party.title, index: offset + 1, count: job.targets.count, threads: width)
                meter.reset()
                guard let fresh = await readAndPlan(job, party) else { record(); return }
                if stopRequested { record(); return end(.stopped) }
                plans[party.id] = fresh.plan
                if confirm, fresh.plan.removalsUnlisted || !Set(fresh.plan.removals.trash.map(\.dedup)).isSubset(of: confirmedTrash) {
                    confirm = false
                    lapsed = true
                    host.log(.replicate, "Replicate to \(party.mask): the new plan lists removals the owner did not confirm, so this account goes on without removals", problem: false)
                }
                if allowTitleFills, !state.titleFillsStillCovered(for: party.id, by: fresh.plan.titleMatchedIDs, listed: !fresh.plan.albumsUnlisted) {
                    allowTitleFills = false
                    titleLapsed = true
                    host.log(.replicate, "Replicate to \(party.mask): the new plan matches albums by title that the owner did not confirm, so this account goes on without filling them", problem: false)
                }
                if !fresh.plan.hasWork {
                    outcome = .ok
                    nothingLeft = true
                    break
                }
            }
            record()
            copied[party.id] = uploaded
            // An apply that exits 0 without its result is not a success: what it did is not known.
            if let failure = failure(of: outcome, needing: done ?? (nothingLeft ? ReplicateTotals() : nil)) { return end(failure) }
            host.log(.replicate, "Replicate to \(party.mask): \(Self.timelineCounts(result))", problem: false)
        }

        // Read each target again and plan once more: what is left, and the
        // storage the copied items are charged.
        state.beginVerifying()
        for (offset, party) in job.targets.enumerated() where results[party.id]?.leftOutDuringRun != true {
            if stopRequested { return end(.stopped) }
            applying = ReplicateApplyProgress(account: party.title, index: offset + 1, count: job.targets.count, verifying: true)
            guard let again = await readAndPlan(job, party) else { return }
            var charge = await Self.readCharge(store.snapshotURL(account: party.id), copied: copied[party.id] ?? [])
            charge?.copies += unnamed[party.id] ?? 0
            if stopRequested { return end(.stopped) }
            results[party.id]?.left = again.plan.summary
            results[party.id]?.charge = charge
            if let charge {
                host.log(.replicate, "Replicate to \(party.mask): \(charge.found) of \(charge.copies) copied items found again, \(charge.items) charged to storage", problem: false)
            }
        }
        applying = nil
        state.finish()
        store.finishRun()
        host.log(.replicate, "Replicate finished", problem: false)
    }

    /// The timeline is the lasting record, so after a try that ended early it
    /// must not write as 0 a removal or a failure it was never told about.
    private static func timelineCounts(_ result: ReplicateTargetResult) -> String {
        let t = result.totals
        guard result.countsAreLowerBound else {
            return "copied \(t.copied), \(t.failed) failed, \(t.albumsCreated) albums created, \(t.trashed) moved to the trash"
                + (t.albumsFailed > 0 ? ", \(t.albumsFailed) album\(t.albumsFailed == 1 ? "" : "s") failed" : "")
        }
        return "copied: \(result.countText(t.copied)); failed: \(result.countText(t.failed)); albums created: \(result.countText(t.albumsCreated))"
            + "; moved to the trash: \(result.removalsSent ? result.countText(t.trashed) : "0")"
            + (t.albumsFailed > 0 ? "; albums failed: \(result.countText(t.albumsFailed))" : "")
    }

    /// Read again at each target's turn and before each retry, since Settings
    /// can change during a run: the account is still ticked for backups, still
    /// switched on for Replicate, and still signed in.
    private func stillATarget(_ id: String) -> Bool {
        eligibility.targets.contains { $0.id == id }
    }

    /// Waits for a rate-limit hold in one-second slices, so Stop is heard.
    private func wait(until: Date) async {
        while !stopRequested {
            let left = until.timeIntervalSince(now())
            if left <= 0 { return }
            await sleep(min(left, 1))
        }
    }

    /// A read that meets Google's 429 is held and asked again under the same rule
    /// as the apply (RateLimiter), not turned into the end of the whole run.
    private func executeHolding(_ request: BridgeRequest, mask: String, onEvent: (BridgeEvent) -> Void) async -> Outcome {
        var limiter = RateLimiter()
        var holds = 0
        while true {
            let outcome = await execute(request, onEvent: onEvent)
            guard outcome == .rateLimited, holds < Self.rateLimitRetries else { return outcome }
            holds += 1
            let until = limiter.hitLimit(at: now())
            host.log(.replicate, "Replicate read of \(mask): Google asked to slow down; waiting \(Int(until.timeIntervalSince(now()))) s, then reading again (retry \(holds) of \(Self.rateLimitRetries))",
                     problem: false)
            let hold = ReplicateHold(until: until, retry: holds, of: Self.rateLimitRetries, threads: 0)
            applying?.hold = hold
            reading?.hold = hold
            await wait(until: until)
            applying?.hold = nil
            reading?.hold = nil
            if stopRequested { return .stopped }
        }
    }

    /// Reads one target again and plans it against the reference's snapshot
    /// from the preview; nil (the run already ended) when either step fails.
    private func readAndPlan(_ job: Job, _ party: Party) async -> (plan: ReplicateTargetPlan, report: SnapshotReport?)? {
        var report: SnapshotReport?
        let outcome = await executeHolding(.snapshot(party.auth, out: store.snapshotURL(account: party.id)), mask: party.mask) { event in
            if case let .snapshot(found) = event { report = found }
        }
        if let failure = failure(of: outcome, needing: report) { end(failure); return nil }
        guard let plan = await planTarget(job, party) else { return nil }
        return (plan, report)
    }

    /// Plans one target against the reference's snapshot and reads the plan
    /// file for what the page lists by name; nil (the run already ended) when
    /// the plan fails.
    private func planTarget(_ job: Job, _ party: Party) async -> ReplicateTargetPlan? {
        var found: (ReplicatePlanSummary, ReplicatePlanSkipped, Bool, ReplicatePlanHeld)?
        let outcome = await execute(planRequest(job, party)) { event in
            if case let .plan(summary, skipped, alarm, _, held) = event { found = (summary, skipped, alarm, held) }
        }
        if let failure = failure(of: outcome, needing: found) { end(failure); return nil }
        guard let found else { end(.message("The uploader did not report a plan.")); return nil }
        let file = await Self.readPlan(store.planURL(target: party.id))
        var plan = ReplicateTargetPlan(summary: found.0, skipped: found.1, alarm: found.2 || (file?.removals.alarm ?? false),
                                       removals: file?.removals ?? ReplicateRemovals(), removalsUnlisted: file == nil,
                                       held: found.3, albums: file?.albums ?? [], albumsUnlisted: file == nil)
        // One entry that cannot be read empties its whole list, and the owner would
        // confirm a list that is shorter than what the plan counts: a list that does
        // not match its count is treated as unreadable, so it is never confirmable.
        if plan.summary.trash != plan.removals.trash.count { plan.removalsUnlisted = true }
        // Every count that has a list: a plan of fills and holds alone would
        // otherwise lose the whole list without a word, and the bridge still
        // holds what it held. `albums_held_shared` leaves out an album that
        // would have received nothing.
        if file?.albumsUnreadable == true
            || plan.summary.titleFills != plan.albumsTitleMatched.count
            || plan.summary.albumsCreate != plan.albumsToCreate.count
            || plan.summary.albumsFill != plan.albumsToFill.count
            || plan.summary.albumsHeldShared != plan.albumsHeldShared.filter({ $0.wouldAdd > 0 }).count
            || plan.summary.albumsHeldUntitled != plan.albumsHeldUntitled.count {
            plan.albumsUnlisted = true
        }
        return plan
    }

    private func planRequest(_ job: Job, _ party: Party) -> BridgeRequest {
        .replicatePlan(source: store.snapshotURL(account: job.reference.id), target: store.snapshotURL(account: party.id),
                       ledger: store.ledgerURL(reference: job.reference.id, target: party.id),
                       out: store.planURL(target: party.id), scopes: scopes)
    }

    /// Returns when the run in flight has ended; tests wait on it.
    public func waitUntilIdle() async {
        await task?.value
    }

    // MARK: - Stop

    /// Ends the bridge child cleanly: it finishes what Google confirmed and
    /// reports `stopped`. A stopped run is started again with Preview, which
    /// plans against the ledger the bridge kept.
    public func stop() {
        guard isRunning else { return }
        stopRequested = true
        bridge.terminate()
    }

    /// An account was removed: its pairing records are kept without album
    /// titles for when it is added again, and the files of a plan on screen,
    /// which hold titles and names, are deleted with the plan.
    public func forget(account id: String) {
        let ledgers = store.stripLedgers(of: id, among: host.replicateAccounts.map(\.id))
        if state.phase == .planned {
            discardPlan()
            notice = "An account was removed since the preview. Preview again."
        } else {
            store.finishRun()
        }
        if ledgers.deleted > 0 {
            host.log(.replicate, "A Replicate pairing record could not be rewritten without album titles, so it was deleted", problem: true)
        }
        if ledgers.stuck > 0 {
            host.log(.replicate, "A Replicate file could not be rewritten or deleted, and may still hold album titles", problem: true)
        }
    }

    /// Files a run left behind (a quit or crash between Preview and
    /// Replicate): removed when nothing is running. A plan on screen is kept,
    /// unless the app is quitting, which ends it.
    public func discardLeftovers(atQuit: Bool = false) {
        guard !isRunning || atQuit, atQuit || state.phase != .planned, store.hasRunFiles else { return }
        store.finishRun()
    }

    // MARK: - Steps

    private enum Outcome: Equatable {
        case ok
        case stopped
        /// Google answered 429 (a `fatal` of kind rate_limit).
        case rateLimited
        case failed(String)
    }

    private func execute(_ request: BridgeRequest, onEvent: (BridgeEvent) -> Void) async -> Outcome {
        // A Stop pressed while the controller was reading a file finds no child
        // to end: the request that would follow it must not start.
        if stopRequested { return .stopped }
        var fatal: (FatalKind, String)?
        var stoppedEvent = false
        do {
            let code = try await bridge.run(request) { event in
                switch event {
                case let .fatal(kind, message): fatal = (kind, message)
                case .stopped: stoppedEvent = true
                default: break
                }
                onEvent(event)
            }
            store.harden()
            if stopRequested || stoppedEvent || code == BridgeProtocol.stoppedStatus { return .stopped }
            // The status names its kind when the `fatal` line never came.
            if fatal == nil, let kind = BridgeProtocol.fatalKind(forExit: code) { fatal = (kind, "exit \(code)") }
            if let fatal {
                if fatal.0 == .request, request.command == "replicate-apply" {
                    // The bridge refuses a plan that does not belong to the snapshots or accounts it was given.
                    return .failed("This plan no longer matches the accounts it was made for, so nothing was changed. Preview again.")
                }
                return fatal.0 == .rateLimit ? .rateLimited : .failed(Self.describe(fatal.0, fatal.1))
            }
            if code != 0 { return .failed("The uploader ended unexpectedly (exit \(code)).") }
            return .ok
        } catch {
            store.harden()
            return stopRequested ? .stopped : .failed(error.localizedDescription)
        }
    }

    /// nil when the step went through and gave what it was asked for.
    private func failure(of outcome: Outcome, needing result: Any?) -> ReplicateRunState.Failure? {
        switch outcome {
        case .stopped: return .stopped
        case .rateLimited: return .message(Self.describe(.rateLimit, ""))
        case let .failed(message): return .message(message)
        case .ok: return result == nil ? .message("The uploader ended without a result, so what it did is not known. Preview again to see what is left.") : nil
        }
    }

    private func end(_ failure: ReplicateRunState.Failure) {
        reading = nil
        applying = nil
        state.fail(failure)
        switch failure {
        case .stopped:
            notice = "Stopped. Preview again to continue where it left off."
            host.log(.replicate, "Replicate stopped", problem: false)
        case let .message(text):
            notice = text
            host.log(.replicate, "Replicate failed: \(text)", problem: true)
        }
        // A run that began copying leaves its ledger; nothing else of it stays.
        store.finishRun()
    }

    public static func describe(_ kind: FatalKind, _ message: String) -> String {
        switch kind {
        case .auth: "Google refused an account (\(message)). Sign in again in Settings > Account."
        case .network: "Google could not be reached (\(message)). Start Replicate again to continue."
        case .rateLimit: "Google kept asking the app to slow down, so Replicate stopped. Preview again later; it continues where it left off."
        case .storageFull: "An account is out of storage (\(message)). Free up space, then preview again."
        case .request: "The app sent the uploader a bad request: \(message)"
        case .internal, .unknown: "The uploader failed: \(message)"
        }
    }

    /// The address as the timeline may carry it: j***@example.com.
    private static func mask(_ account: BackupAccount) -> String {
        account.email.map(Redactor.maskEmail) ?? "an account"
    }

    nonisolated private static func readPlan(_ url: URL) async -> ReplicatePlanFile? {
        await Task.detached { try? ReplicatePlanFile.read(url) }.value
    }

    nonisolated private static func readCharge(_ url: URL, copied: Set<String>) async -> ReplicateCharge? {
        await Task.detached { (try? ReplicateSnapshotFile.read(url))?.charged(for: copied) }.value
    }

    // MARK: - Fixture

    #if DEBUG
    public enum FixtureStage { case idle, planned, finished }

    /// Snapshot fixtures only: a state to draw, without a bridge or a file.
    public func applyFixture(stage: FixtureStage, plans: [String: ReplicateTargetPlan] = [:], results: [String: ReplicateTargetResult] = [:],
                      reads: [String: SnapshotReport] = [:], confirm: [String] = [], confirmTitleFills: [String] = [], running: ReplicateApplyProgress? = nil) {
        state = ReplicateRunState()
        self.plans = plans
        self.results = results
        self.reads = reads
        reading = nil
        applying = nil
        notice = nil
        guard stage != .idle else { return }
        state.beginReading()
        state.planned(removals: plans.mapValues(\.removalCount), titleFills: plans.mapValues(\.titleMatchedIDs))
        for target in confirm { state.confirmRemovals(target: target) }
        for target in confirmTitleFills { state.confirmTitleFills(target: target) }
        if let running {
            state.beginApplying()
            applying = running
            return
        }
        guard stage == .finished else { return }
        state.beginApplying()
        state.beginVerifying()
        state.finish()
    }
    #endif
}
