import Foundation
import Observation
import PhotosBackupCore

/// What the controller needs from the app: accounts, their credentials, the
/// saved reference choice, the upload parallelism, whether a backup runs and
/// the timeline. AppModel is the one real host; tests pass a stand-in so no
/// keychain or support folder is touched.
@MainActor
protocol ReplicateHost: AnyObject {
    /// Signed in, not removed, in run order.
    var replicateAccounts: [BackupAccount] { get }
    /// The accounts that have a credential in the keychain (cached by the model).
    var replicateCredentialAccounts: Set<String> { get }
    func replicateCredential(for id: String) -> String?
    var replicateReferenceChoice: String? { get set }
    /// Downloads and uploads at once in `replicate-apply`.
    var replicateThreads: Int { get }
    /// A backup holds the accounts: Replicate waits for it.
    var isBackupRunning: Bool { get }
    func log(_ category: EventCategory, _ message: String, problem: Bool)
}

/// One bridge request at a time, its events handed over in order; the
/// controller's only door to the uploader, so a test can stand in for it.
@MainActor
protocol ReplicateBridge: AnyObject {
    func run(_ request: BridgeRequest, onEvent: (BridgeEvent) -> Void) async throws -> Int32
    /// SIGTERM: the bridge treats it as a stop and ends the request cleanly.
    func terminate()
}

/// A one-shot bridge child per request, as the account check and the
/// Messages media scan use. Credentials go in the request body over stdin.
@MainActor
final class ProcessReplicateBridge: ReplicateBridge {
    private let process = BridgeProcess()
    private let workDirectory: URL
    private let log: URL

    init(workDirectory: URL, log: URL) {
        self.workDirectory = workDirectory
        self.log = log
    }

    func run(_ request: BridgeRequest, onEvent: (BridgeEvent) -> Void) async throws -> Int32 {
        guard let runtime = BridgeRuntime.locate() else {
            throw BridgeProcess.LaunchError(errorDescription: "The uploader is not installed. Reinstall Photos Backup and try again.")
        }
        return try await process.run(request, runtime: runtime, workDirectory: workDirectory, log: log, onEvent: onEvent)
    }

    func terminate() { process.terminate() }
}

/// What the preview found for one target.
struct ReplicateTargetPlan: Equatable {
    var summary: ReplicatePlanSummary
    var skipped: ReplicatePlanSkipped
    /// Raised by the bridge: the reference read looks incomplete, or the
    /// removals are a large share of the target. Shown before anything else.
    var alarm: Bool
    var removals: ReplicateRemovals
    /// The plan file could not be read, so the removals cannot be listed by
    /// name; none is ever applied that the owner has not seen listed.
    var removalsUnlisted = false

    /// Items the warning sheet lists, and the number a confirmation covers.
    var removalCount: Int { removalsUnlisted ? 0 : removals.trash.count }
    var hasWork: Bool { !summary.isEmpty }
}

struct ReplicateFailedItem: Equatable {
    var name: String
    var message: String
}

struct ReplicateTargetResult: Equatable {
    var totals = ReplicateTotals()
    /// What a fresh read and plan still find to do; nil if that read failed.
    var left: ReplicatePlanSummary?
    /// What the target charges for the items this run copied; nil if unread.
    var charge: ReplicateCharge?
    var failures: [ReplicateFailedItem] = []
    var removalsConfirmed = false
}

struct ReplicateReadProgress: Equatable {
    enum Step: Equatable { case reading, planning }
    var step: Step
    var account: String
    var isReference: Bool
    /// Position among the reads (or plans) of this preview.
    var index: Int
    var count: Int
    var pages = 0
    var items = 0
}

struct ReplicateApplyProgress: Equatable {
    var account: String
    var index: Int
    var count: Int
    var phase: ReplicatePhase = .copy
    var done: Int64 = 0
    var total: Int64 = 0
    var bytesDown: Int64 = 0
    var bytesUp: Int64 = 0
    var rate: String?
    /// After the copy: the target is read again and planned once more.
    var verifying = false
}

/// Replicate (docs/REPLICATE.md): brings every other signed-in account in
/// line with one reference account. Preview reads and plans; Replicate applies
/// one target at a time, then reads the target again to say what is left and
/// what the copied items cost in storage. The same shape as ICloudSource and
/// MessagesArchiveController: one object the section reads.
@MainActor
@Observable
final class ReplicateController {
    private(set) var state = ReplicateRunState()
    private(set) var plans: [String: ReplicateTargetPlan] = [:]
    private(set) var results: [String: ReplicateTargetResult] = [:]
    /// What each account's read found, by account id.
    private(set) var reads: [String: SnapshotReport] = [:]
    private(set) var reading: ReplicateReadProgress?
    private(set) var applying: ReplicateApplyProgress?
    /// Why the last run did not go through, in words for the page.
    private(set) var notice: String?
    var scopes = ReplicateScopes()

    @ObservationIgnored private unowned let host: any ReplicateHost
    @ObservationIgnored private let store: ReplicateStore
    @ObservationIgnored private let bridge: any ReplicateBridge
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var meter = ReplicateRateMeter()
    /// Failed items kept for the page; a run of many thousands lists the first.
    private static let failureListLimit = 200

    init(host: any ReplicateHost, store: ReplicateStore, bridge: any ReplicateBridge, now: @escaping () -> Date = Date.init) {
        self.host = host
        self.store = store
        self.bridge = bridge
        self.now = now
    }

    // MARK: - What the page reads

    var isRunning: Bool { state.isRunning }

    var eligibility: ReplicateEligibility.Result {
        ReplicateEligibility.evaluate(accounts: host.replicateAccounts, credentials: host.replicateCredentialAccounts,
                                      chosen: host.replicateReferenceChoice)
    }

    var accounts: [BackupAccount] { host.replicateAccounts }

    var backupIsRunning: Bool { host.isBackupRunning }

    var canPreview: Bool {
        state.canPreview && !host.isBackupRunning && eligibility.blocked == nil
    }

    var canReplicate: Bool {
        state.canApply && !host.isBackupRunning && plans.values.contains { $0.hasWork }
    }

    func title(of id: String) -> String {
        host.replicateAccounts.first { $0.id == id }?.title ?? "Google account"
    }

    // MARK: - Choosing

    /// The account the others follow, remembered across launches. Not while
    /// running; a plan made for another reference is dropped.
    func chooseReference(_ id: String) {
        guard !isRunning, host.replicateAccounts.contains(where: { $0.id == id }) else { return }
        guard host.replicateReferenceChoice != id else { return }
        host.replicateReferenceChoice = id
        discardPlan()
    }

    /// The warning sheet's confirming action: this target's removals run.
    func confirmRemovals(for target: String) {
        guard plans[target]?.removalsUnlisted == false else { return }
        state.confirmRemovals(target: target)
    }

    func withdrawRemovals(for target: String) {
        state.withdrawConfirmation(target: target)
    }

    func removalsConfirmed(for target: String) -> Bool { state.confirmsRemovals(for: target) }

    private func discardPlan() {
        plans = [:]
        results = [:]
        reads = [:]
        notice = nil
        state.reset()
        store.finishRun()
    }

    // MARK: - Preview

    func preview() {
        guard task == nil, state.canPreview else { return }
        guard !host.isBackupRunning else {
            notice = "A backup is running. Replicate can start when it ends."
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
        host.log(.run, "Replicate preview started: reference \(job.reference.mask), \(job.targets.count) target\(job.targets.count == 1 ? "" : "s")", problem: false)

        let parties = [job.reference] + job.targets
        for (offset, party) in parties.enumerated() {
            if stopRequested { return end(.stopped) }
            reading = ReplicateReadProgress(step: .reading, account: party.title, isReference: offset == 0, index: offset + 1, count: parties.count)
            var report: SnapshotReport?
            let outcome = await execute(.snapshot(party.auth, out: store.snapshotURL(account: party.id))) { event in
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
                    host.log(.run, "Replicate read of \(party.mask) was incomplete; nothing is removed on the strength of it", problem: true)
                }
            }
        }

        for (offset, party) in job.targets.enumerated() {
            if stopRequested { return end(.stopped) }
            reading = ReplicateReadProgress(step: .planning, account: party.title, isReference: false, index: offset + 1, count: job.targets.count)
            var found: (ReplicatePlanSummary, ReplicatePlanSkipped, Bool)?
            let outcome = await execute(.replicatePlan(source: store.snapshotURL(account: job.reference.id), target: store.snapshotURL(account: party.id),
                                                       ledger: store.ledgerURL(reference: job.reference.id, target: party.id),
                                                       out: store.planURL(target: party.id), scopes: scopes)) { event in
                if case let .plan(summary, skipped, alarm, _) = event { found = (summary, skipped, alarm) }
            }
            if let failure = failure(of: outcome, needing: found) { return end(failure) }
            guard let found else { return end(.message("The uploader did not report a plan.")) }
            let file = await Self.readPlan(store.planURL(target: party.id))
            plans[party.id] = ReplicateTargetPlan(summary: found.0, skipped: found.1, alarm: found.2 || (file?.removals.alarm ?? false),
                                                  removals: file?.removals ?? ReplicateRemovals(), removalsUnlisted: file == nil)
            host.log(.run, "Replicate planned \(party.mask): \(found.0.copy) to copy, \(found.0.trash) removal\(found.0.trash == 1 ? "" : "s")"
                + (found.2 ? ", alarm raised" : ""), problem: found.2)
        }
        reading = nil
        state.planned(removals: plans.mapValues(\.removalCount))
        host.log(.run, "Replicate preview finished", problem: false)
    }

    // MARK: - Replicate

    func replicate() {
        guard task == nil, state.canApply else { return }
        guard !host.isBackupRunning else {
            notice = "A backup is running. Replicate can start when it ends."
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
        let threads = host.replicateThreads
        stopRequested = false
        notice = nil
        results = [:]
        guard state.beginApplying() else { return }
        task = Task { [weak self] in
            await self?.runApply(job, confirmations: confirmations, threads: threads)
            self?.task = nil
        }
    }

    private func runApply(_ job: Job, confirmations: [String: Bool], threads: Int) async {
        host.log(.run, "Replicate started: reference \(job.reference.mask), \(job.targets.count) target\(job.targets.count == 1 ? "" : "s"), \(threads) at a time", problem: false)
        var copied: [String: Set<String>] = [:]
        for (offset, party) in job.targets.enumerated() {
            if stopRequested { return end(.stopped) }
            let confirm = confirmations[party.id] ?? false
            applying = ReplicateApplyProgress(account: party.title, index: offset + 1, count: job.targets.count)
            meter.reset()
            var result = ReplicateTargetResult(removalsConfirmed: confirm)
            var uploaded = Set<String>()
            var done: ReplicateTotals?
            let request = BridgeRequest.replicateApply(party.auth, sourceAuthData: job.reference.auth, plan: store.planURL(target: party.id),
                                                       source: store.snapshotURL(account: job.reference.id), target: store.snapshotURL(account: party.id),
                                                       ledger: store.ledgerURL(reference: job.reference.id, target: party.id),
                                                       workDir: store.workDirectory, threads: threads, confirmRemovals: confirm)
            let outcome = await execute(request) { event in
                switch event {
                case let .replicateProgress(phase, doneCount, total, down, up):
                    meter.record(down: down, up: up, at: now())
                    applying?.phase = phase
                    applying?.done = doneCount
                    applying?.total = total
                    applying?.bytesDown = down
                    applying?.bytesUp = up
                    applying?.rate = meter.description
                case let .replicateItem(dedup, _, existing):
                    if !existing { uploaded.insert(dedup) }
                case let .replicateItemFailed(_, name, message, _):
                    if result.failures.count < Self.failureListLimit {
                        result.failures.append(ReplicateFailedItem(name: name ?? "A file", message: message))
                    }
                case let .replicateDone(totals):
                    done = totals
                default:
                    break
                }
            }
            if let totals = done { result.totals = totals }
            results[party.id] = result
            copied[party.id] = uploaded
            if let failure = failure(of: outcome, needing: done) { return end(failure) }
            let t = result.totals
            host.log(.run, "Replicate to \(party.mask): copied \(t.copied), \(t.failed) failed, \(t.albumsCreated) albums created, \(t.trashed) moved to the trash",
                     problem: t.failed > 0)
        }

        // Read each target again and plan once more: what is left, and the
        // storage the copied items are charged.
        state.beginVerifying()
        for (offset, party) in job.targets.enumerated() {
            if stopRequested { return end(.stopped) }
            applying = ReplicateApplyProgress(account: party.title, index: offset + 1, count: job.targets.count, verifying: true)
            var report: SnapshotReport?
            var outcome = await execute(.snapshot(party.auth, out: store.snapshotURL(account: party.id))) { event in
                if case let .snapshot(found) = event { report = found }
            }
            if let failure = failure(of: outcome, needing: report) { return end(failure) }
            var left: ReplicatePlanSummary?
            outcome = await execute(.replicatePlan(source: store.snapshotURL(account: job.reference.id), target: store.snapshotURL(account: party.id),
                                                   ledger: store.ledgerURL(reference: job.reference.id, target: party.id),
                                                   out: store.planURL(target: party.id), scopes: scopes)) { event in
                if case let .plan(summary, _, _, _) = event { left = summary }
            }
            if let failure = failure(of: outcome, needing: left) { return end(failure) }
            let charge = await Self.readCharge(store.snapshotURL(account: party.id), copied: copied[party.id] ?? [])
            results[party.id]?.left = left
            results[party.id]?.charge = charge
            if let charge {
                host.log(.run, "Replicate to \(party.mask): \(charge.found) copied items found again, \(charge.items) charged to storage", problem: charge.items > 0)
            }
        }
        applying = nil
        state.finish()
        store.finishRun()
        host.log(.run, "Replicate finished", problem: false)
    }

    /// Returns when the run in flight has ended; tests wait on it.
    func waitUntilIdle() async {
        await task?.value
    }

    // MARK: - Stop

    /// Ends the bridge child cleanly: it finishes what Google confirmed and
    /// reports `stopped`. A stopped run is started again with Preview, which
    /// plans against the ledger the bridge kept.
    func stop() {
        guard isRunning else { return }
        stopRequested = true
        bridge.terminate()
    }

    /// Files a run left behind (a quit or crash between Preview and
    /// Replicate): removed when nothing is running. A plan on screen is kept,
    /// unless the app is quitting, which ends it.
    func discardLeftovers(atQuit: Bool = false) {
        guard !isRunning || atQuit, atQuit || state.phase != .planned, store.hasRunFiles else { return }
        store.finishRun()
    }

    // MARK: - Steps

    private enum Outcome: Equatable {
        case ok
        case stopped
        case failed(String)
    }

    private func execute(_ request: BridgeRequest, onEvent: (BridgeEvent) -> Void) async -> Outcome {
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
            if let fatal { return .failed(Self.describe(fatal.0, fatal.1)) }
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
        case let .failed(message): return .message(message)
        case .ok: return result == nil ? .message("The uploader finished without the answer Replicate needed.") : nil
        }
    }

    private func end(_ failure: ReplicateRunState.Failure) {
        reading = nil
        applying = nil
        state.fail(failure)
        switch failure {
        case .stopped:
            notice = "Stopped. Preview again to continue where it left off."
            host.log(.run, "Replicate stopped", problem: false)
        case let .message(text):
            notice = text
            host.log(.run, "Replicate failed: \(text)", problem: true)
        }
        // A run that began copying leaves its ledger; nothing else of it stays.
        store.finishRun()
    }

    static func describe(_ kind: FatalKind, _ message: String) -> String {
        switch kind {
        case .auth: "Google refused an account (\(message)). Sign in again in Settings > Account."
        case .network: "Google could not be reached (\(message)). Start Replicate again to continue."
        case .rateLimit: "Google asked the app to slow down, so Replicate stopped. Preview again later; it continues where it left off."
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
    enum FixtureStage { case idle, planned, finished }

    /// Snapshot fixtures only: a state to draw, without a bridge or a file.
    func applyFixture(stage: FixtureStage, plans: [String: ReplicateTargetPlan] = [:], results: [String: ReplicateTargetResult] = [:],
                      reads: [String: SnapshotReport] = [:], confirm: [String] = []) {
        state = ReplicateRunState()
        self.plans = plans
        self.results = results
        self.reads = reads
        reading = nil
        applying = nil
        notice = nil
        guard stage != .idle else { return }
        state.beginReading()
        state.planned(removals: plans.mapValues(\.removalCount))
        for target in confirm { state.confirmRemovals(target: target) }
        guard stage == .finished else { return }
        state.beginApplying()
        state.beginVerifying()
        state.finish()
    }
    #endif
}

extension AppModel: ReplicateHost {
    var replicateAccounts: [BackupAccount] { accounts }
    var replicateCredentialAccounts: Set<String> { credentialAccounts }
    func replicateCredential(for id: String) -> String? { credential(for: id) }

    /// Kept in the settings blob (an optional field older settings lack).
    var replicateReferenceChoice: String? {
        get { settings.replicateReference }
        set { settings.replicateReference = newValue }
    }

    /// Replicate runs one fixed width, with no climb to find a better one: a
    /// number chosen in Settings is used as chosen, and Automatic starts where
    /// an automatic backup does (UploadParallelism.initial), since Google
    /// takes about 4 to 6 commits at once from one account (measured
    /// 2026-11-05, see AccountRunner) and nothing here adapts to a refusal.
    var replicateThreads: Int { settings.threadsAutomatic ? UploadParallelism.initial : settings.threads }

    var isBackupRunning: Bool { isBackingUp }
}
