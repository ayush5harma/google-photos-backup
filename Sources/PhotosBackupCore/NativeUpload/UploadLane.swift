import Foundation

/// One exported file, ready for every account that planned its asset.
public struct StagedItem: Sendable, Equatable {
    public let assetID: String
    public let file: URL
    public let fileName: String
    public let sha1: Data
    /// The capture time (PHAsset.creationDate), sent in whole seconds.
    public let timestamp: Date
    public let size: Int64
    /// Skip the hash check: Google lost the key it had for these bytes
    /// (BackupState.forcedUploads), so the check could hand it back.
    public let force: Bool

    public init(assetID: String, file: URL, fileName: String, sha1: Data, timestamp: Date, size: Int64, force: Bool = false) {
        self.assetID = assetID
        self.file = file
        self.fileName = fileName
        self.sha1 = sha1
        self.timestamp = timestamp
        self.size = size
        self.force = force
    }

    public func forced(_ force: Bool) -> StagedItem {
        StagedItem(assetID: assetID, file: file, fileName: fileName, sha1: sha1, timestamp: timestamp, size: size, force: force)
    }
}

/// What became of one item in one account.
public enum ItemOutcome: Sendable, Equatable {
    /// Google gave a media key: the only proof of an upload. `existing`: it
    /// had these bytes already (the hash check found them).
    case committed(mediaKey: String, existing: Bool)
    /// Failed for this run; `retryable`: sending the file again may work.
    case failed(message: String, retryable: Bool)
    /// Not sent, or sent without an answer (stop, pause, the account's part
    /// ended): it stays un-uploaded, never failed, and the next run sends it.
    case notSent

    public var mediaKey: String? {
        if case let .committed(key, _) = self { key } else { nil }
    }
}

/// Why an account's part of a run ended early. The other accounts carry on.
public struct LaneHalt: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Google refused the account (sign in again).
        case auth
        /// The account has no room left.
        case storageFull
        /// Google could not be reached through every attempt.
        case network
        /// Google kept answering 429 through RateLimiter.maximumHoldsPerRun holds.
        case rateLimit
    }

    public let kind: Kind
    public let message: String

    public init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }
}

public enum LaneEnd: Sendable, Equatable {
    /// Every item has an outcome other than notSent.
    case finished
    /// Stop, pause or cancellation: what was not answered is notSent.
    case stopped
    case halted(LaneHalt)
}

/// One account's uploads, as the bridge's `upload` command does them, with
/// the Mac engine's decisions between its requests:
///
/// - each item's hash is looked up first unless it is forced; a key Google
///   already has is recorded as existing, and the file is not sent;
/// - up to `parallelism.current` files go up at once (UploadParallelism
///   moves it between rounds from what each round measured);
/// - finished uploads are gathered and committed up to 20 a request
///   (GooglePhotosClient.commitBatchSize, the bridge's CommitBatcher), and an
///   item a batch answered without a key is committed alone (commitOne);
/// - failures are classified (GooglePhotosError.failureClass) and decided by
///   RetryTracker: a retryable one goes in a later round after its backoff,
///   a 429 holds the account (RateLimiter) and costs no attempt, a permanent
///   one fails; auth and a full account end the account's part, as does a
///   network failure that spent its attempts.
///
/// Sends may overlap (the iOS engine, since 2026-12-29, starts a batch while
/// the one before is being committed): only one of them uploads at a time, so
/// the account never has more uploads going than `parallelism.current`.
///
/// A media key is the only proof of an upload: an item is reported
/// committed only with the key Google issued for it, so the caller never
/// records anything without one.
public actor UploadLane {
    /// Called before every round with the moment the round may start (a
    /// retry's backoff or Google's hold; nil when nothing is due). Returns
    /// false to stop: the caller's stop, pause, or a condition it gave up
    /// waiting for. It also waits out the caller's own conditions.
    public typealias Waiter = @Sendable (_ until: Date?) async -> Bool
    /// Each item's outcome as soon as it has one; awaited, so a committed
    /// key can be recorded before the lane moves on.
    public typealias Reporter = @Sendable (_ assetID: String, _ outcome: ItemOutcome) async -> Void

    public nonisolated let account: String
    private let client: any GooglePhotosUploading
    private let quality: UploadQuality
    private let now: @Sendable () -> Date
    public private(set) var parallelism: UploadParallelism
    public private(set) var retries: RetryTracker
    public private(set) var rateLimiter = RateLimiter()
    /// When Google last answered 429: a round begun before then says
    /// nothing about the hold that followed, and must not clear it.
    private var limitedAt: Date?
    /// The send whose uploads are going, and those queued behind it.
    private var uploading = false
    private var queued: [CheckedContinuation<Void, Never>] = []
    /// Hashes of files that are up and whose commit has not answered, and
    /// the send waiting for one of them.
    private var uncommitted: Set<Data> = []
    private var awaitingCommit: [CheckedContinuation<Void, Never>] = []

    public init(account: String, client: any GooglePhotosUploading, quality: UploadQuality, parallelism: UploadParallelism,
                retries: RetryTracker = RetryTracker(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.account = account
        self.client = client
        self.quality = quality
        self.parallelism = parallelism
        self.retries = retries
        self.now = now
    }

    /// Google's hold on this account, if one is running.
    public func hold(at date: Date) -> Date? { rateLimiter.hold(at: date) }

    /// Google's 429 on a call outside `send` (an album call): holds the
    /// account as a refused upload does. True when the run should give up.
    public func hitRateLimit() -> Bool {
        limitedAt = now()
        rateLimiter.hitLimit(at: now())
        return rateLimiter.runShouldGiveUp
    }

    public func runStarted() { rateLimiter.runStarted() }

    /// Where the sends stand, for the tests to wait on: whether one has the
    /// turn to upload, how many queue for it, how many wait for a commit.
    var turnTaken: Bool { uploading }
    var sendsQueued: Int { queued.count }
    var sendsAwaitingCommit: Int { awaitingCommit.count }

    /// The network's ceiling, also for the files of a round already going.
    public func recap(_ cap: Int) { parallelism.recap(cap) }

    public static let rateLimitGiveUp = "\(EventPhrase.rateLimited) through \(RateLimiter.maximumHoldsPerRun) waits in a row, "
        + "so this run stopped; the next run tries again."

    /// Sends `items` until each is committed, has failed for this run, or the
    /// lane stops; every item gets exactly one outcome through `report`.
    /// `uploadsDone` is said each time the files of a round are up and only
    /// their commit is left: the moment for the next send to begin.
    public func send(_ items: [StagedItem], wait: Waiter, report: Reporter,
                     uploadsDone: (@Sendable () async -> Void)? = nil) async -> LaneEnd {
        // The largest first, so a long video starts early (the Mac's order).
        var pending = StagingWindow.largestFirst(items, size: \.size)
        var retryAt: Date?
        var firstRound = true
        while !pending.isEmpty {
            let until = [retryAt, rateLimiter.hold(at: now())].compactMap { $0 }.max()
            var mayGo = Task.isCancelled ? false : await wait(until)
            var holdsTurn = false
            if mayGo, !Task.isCancelled {
                var waited = await takeTurn()
                holdsTurn = true
                // The same bytes under another item: once Google has them,
                // the hash check finds them and they are not sent again.
                while pending.contains(where: { uncommitted.contains($0.sha1) }) {
                    await withCheckedContinuation { awaitingCommit.append($0) }
                    waited = true
                }
                if waited {
                    // What holds or stops a run may have changed meanwhile.
                    mayGo = Task.isCancelled ? false : await wait(rateLimiter.hold(at: now()))
                }
            }
            if !mayGo || Task.isCancelled {
                // A cancel can land at any point after the turn was taken.
                if holdsTurn { giveTurn() }
                await Self.notSent(pending, report)
                return .stopped
            }
            retryAt = nil
            let round = await sendRound(pending, report: report, uploadsDone: uploadsDone)

            var next: [StagedItem] = []
            var limited = round.rateLimited
            var serverFailures = 0
            var halt: LaneHalt?
            for (item, error) in round.failures {
                if let kind = Self.endsPart(error) {
                    halt = halt ?? LaneHalt(kind: kind, message: error.message)
                    next.append(item)
                    continue
                }
                let failure = error.failureClass
                if failure == .retryable { serverFailures += 1 }
                if failure == .rateLimited { limited = true }
                switch retries.failed(item.assetID, as: failure) {
                case let .retry(after):
                    let at = now().addingTimeInterval(after)
                    retryAt = max(retryAt ?? at, at)
                    next.append(item)
                case .waitForRateLimit:
                    next.append(item)
                case .giveUp:
                    await report(item.assetID, .failed(message: error.message, retryable: failure != .permanent))
                    // Attempts spent and Google still unreachable: the
                    // account's part ends as a Mac run's does.
                    if case .network = error { halt = halt ?? LaneHalt(kind: .network, message: error.message) }
                }
            }
            parallelism.measured(UploadSample(bytes: round.bytes, seconds: now().timeIntervalSince(round.startedAt), items: round.uploaded,
                                              rateLimited: limited, serverFailures: serverFailures, requested: pending.count,
                                              firstRound: firstRound))
            firstRound = false
            if let halt {
                await Self.notSent(next + round.unanswered, report)
                return .halted(halt)
            }
            if !round.unanswered.isEmpty {
                await Self.notSent(next + round.unanswered, report)
                return .stopped
            }
            if limited {
                limitedAt = now()
                if !round.held { rateLimiter.hitLimit(at: now()) }
                if rateLimiter.runShouldGiveUp {
                    await Self.notSent(next, report)
                    return .halted(LaneHalt(kind: .rateLimit, message: Self.rateLimitGiveUp))
                }
            } else if round.committed > 0, limitedAt.map({ $0 <= round.startedAt }) ?? true {
                rateLimiter.batchSucceeded()
            }
            pending = next
        }
        return .finished
    }

    /// Auth trouble and a full account cannot be fixed by sending again:
    /// the account's part ends and its unsent items wait for the next run.
    private static func endsPart(_ error: GooglePhotosError) -> LaneHalt.Kind? {
        switch error {
        case .auth, .invalidCredential: .auth
        case .storageFull: .storageFull
        default: nil
        }
    }

    private static func notSent(_ items: [StagedItem], _ report: Reporter) async {
        for item in items { await report(item.assetID, .notSent) }
    }

    // MARK: - Turns

    /// Waits for the uploads of the send before; true when there was one.
    private func takeTurn() async -> Bool {
        guard uploading else {
            uploading = true
            return false
        }
        // Handed over by giveTurn: `uploading` stays true. A cancelled send
        // still waits, as the one ahead is cancelled with it and ends.
        await withCheckedContinuation { queued.append($0) }
        return true
    }

    private func giveTurn() {
        if queued.isEmpty {
            uploading = false
        } else {
            queued.removeFirst().resume()
        }
    }

    // MARK: - One round

    private struct Round {
        let startedAt: Date
        var failures: [(StagedItem, GooglePhotosError)] = []
        /// Sent but not answered: the round was cancelled.
        var unanswered: [StagedItem] = []
        var committed = 0
        var uploaded = 0
        var bytes: Int64 = 0
        var rateLimited = false
        /// The hold for this round's 429 has been started.
        var held = false
    }

    private enum Step: Sendable {
        case existing(StagedItem, String)
        case uploaded(StagedItem, UploadedFile)
        case failed(StagedItem, GooglePhotosError)
    }

    /// The bridge's one request: hash checks and uploads `parallelism` at a
    /// time, commits gathered 20 at a time as uploads finish, the rest at
    /// the end, after the turn is given to the next send.
    private func sendRound(_ items: [StagedItem], report: Reporter, uploadsDone: (@Sendable () async -> Void)?) async -> Round {
        var round = Round(startedAt: now())
        let client = client
        var gathered: [(StagedItem, UploadedFile)] = []
        var mine: Set<Data> = []
        await withTaskGroup(of: Step.self) { group in
            var queue = items[...]
            var going = 0
            // Read each time: a change of network moves the level mid-round.
            func fill() {
                while !Task.isCancelled, going < max(1, parallelism.current), let item = queue.popFirst() {
                    going += 1
                    group.addTask { await Self.prepare(item, client: client) }
                }
            }
            fill()
            while let step = await group.next() {
                going -= 1
                switch step {
                case let .existing(item, key):
                    round.committed += 1
                    await report(item.assetID, .committed(mediaKey: key, existing: true))
                case let .uploaded(item, file):
                    gathered.append((item, file))
                    uncommitted.insert(item.sha1)
                    mine.insert(item.sha1)
                    // The last uploads are not committed here: the turn is
                    // given up first.
                    if gathered.count >= GooglePhotosClient.commitBatchSize, going > 0 || !queue.isEmpty, !Task.isCancelled {
                        await commit(gathered, into: &round, report: report)
                        gathered = []
                    }
                case let .failed(item, error):
                    if Task.isCancelled {
                        round.unanswered.append(item)
                    } else {
                        if error.failureClass == .rateLimited { round.rateLimited = true }
                        round.failures.append((item, error))
                    }
                }
                fill()
            }
            // Cancelled: what never started is unanswered too.
            round.unanswered += queue
        }
        // The next send begins now, so what this round already knows must be
        // in force first: a 429 holds it, and a refusal that ends the part
        // does not call it in at all.
        if round.rateLimited {
            limitedAt = now()
            rateLimiter.hitLimit(at: now())
            round.held = true
        }
        giveTurn()
        if !Task.isCancelled, !round.failures.contains(where: { Self.endsPart($0.1) != nil }) { await uploadsDone?() }
        if Task.isCancelled {
            // Uploaded bytes without a commit are not a backup; the next run's
            // hash check finds any Google did keep.
            round.unanswered += gathered.map(\.0)
        } else if !gathered.isEmpty {
            await commit(gathered, into: &round, report: report)
        }
        // Answered, refused or given up: whoever waited for these may look.
        uncommitted.subtract(mine)
        awaitingCommit.forEach { $0.resume() }
        awaitingCommit = []
        return round
    }

    private static func prepare(_ item: StagedItem, client: any GooglePhotosUploading) async -> Step {
        do {
            if !item.force, let key = try await client.findRemoteMedia(sha1: item.sha1) {
                return .existing(item, key)
            }
            let file = try await client.upload(file: item.file, fileName: item.fileName, sha1: item.sha1,
                                               timestamp: item.timestamp, progress: nil)
            return .uploaded(item, file)
        } catch {
            return .failed(item, error)
        }
    }

    /// Up to 20 per request; an item a batch answered without a key goes
    /// alone. A commit refused as a whole fails each of its items alike.
    private func commit(_ batch: [(StagedItem, UploadedFile)], into round: inout Round, report: Reporter) async {
        let keys: [String?]
        do {
            keys = try await client.commit(batch.map(\.1), quality: quality)
        } catch {
            for (item, _) in batch { failure(item, error, into: &round) }
            return
        }
        for ((item, file), key) in zip(batch, keys) {
            var mediaKey = key
            if mediaKey == nil {
                do {
                    mediaKey = try await client.commitOne(file, quality: quality)
                } catch {
                    failure(item, error, into: &round)
                    continue
                }
            }
            guard let mediaKey else { continue }
            round.committed += 1
            round.uploaded += 1
            round.bytes += item.size
            await report(item.assetID, .committed(mediaKey: mediaKey, existing: false))
        }
        // A shorter answer than the batch: the rest had no key at all.
        for (item, _) in batch.dropFirst(keys.count) {
            failure(item, .invalidResponse("Google's commit answer left this item out."), into: &round)
        }
    }

    private func failure(_ item: StagedItem, _ error: GooglePhotosError, into round: inout Round) {
        if Task.isCancelled {
            round.unanswered.append(item)
            return
        }
        if error.failureClass == .rateLimited { round.rateLimited = true }
        round.failures.append((item, error))
    }
}
