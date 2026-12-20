import Foundation

/// Which accounts Replicate reads from and writes to, decided without UI.
public enum ReplicateEligibility {
    public enum Reason: String, Equatable, Sendable {
        /// An account added next to others waits for its storage check, as
        /// for a backup: Replicate fills an account as fast as it can.
        case storageNotChecked
        case noSignIn
        /// Backups go only to the ticked accounts and this one is not ticked:
        /// the owner left it out on purpose, so Replicate does not fill it.
        case leftOutOfBackups

        public var text: String {
            switch self {
            case .leftOutOfBackups: "It is left out of backups (Settings > Account), so Replicate does not fill it"
            case .storageNotChecked: "Its storage check is not done yet (Settings > Account)"
            case .noSignIn: "Its sign-in is missing; sign in again in Settings > Account"
            }
        }
    }

    public struct Excluded: Equatable, Sendable {
        public let account: BackupAccount
        public let reason: Reason
    }

    public enum Blocked: Equatable, Sendable {
        /// Fewer than two accounts are signed in.
        case needsTwoAccounts
        /// The reference has no usable sign-in.
        case referenceSignedOut
        /// Every other account is excluded.
        case noTarget
        /// Every eligible account has its "Replicate to this account" switch off.
        case allSwitchedOff

        public var text: String {
            switch self {
            case .needsTwoAccounts: "Sign in a second Google account to use Replicate."
            case .referenceSignedOut: "The reference account's sign-in is missing. Sign in again in Settings > Account."
            case .noTarget: "No other account can be replicated to yet."
            case .allSwitchedOff: "Every account's \"Replicate to this account\" switch is off. Turn one on to preview."
            }
        }
    }

    public struct Result: Equatable, Sendable {
        /// The account the others follow; nil with fewer than two accounts.
        public let reference: BackupAccount?
        /// Accounts Replicate could fill: each has a switch on the page.
        public let eligible: [BackupAccount]
        /// The eligible accounts whose switch is on: the only ones a preview or a run touches.
        public let targets: [BackupAccount]
        public let excluded: [Excluded]
        public let blocked: Blocked?
    }

    /// - Parameters:
    ///   - accounts: signed in, not removed, in run order (AccountLibrary.accounts).
    ///   - credentials: the accounts that have a credential in the keychain.
    ///   - chosen: the owner's remembered reference; an id that is no longer
    ///     signed in falls back to the first account.
    ///   - backupChoice: "Back up to"; under `.chosen` an account that is not
    ///     ticked is left out of backups and is not a target.
    ///   - switchedOff: accounts whose "Replicate to this account" switch is off.
    public static func evaluate(accounts: [BackupAccount], credentials: Set<String>, chosen: String?,
                                backupChoice: AccountsChoice = .all, switchedOff: Set<String> = []) -> Result {
        guard accounts.count >= 2 else {
            return Result(reference: accounts.first, eligible: [], targets: [], excluded: [], blocked: .needsTwoAccounts)
        }
        let reference = accounts.first { $0.id == chosen } ?? accounts[0]
        var targets: [BackupAccount] = []
        var excluded: [Excluded] = []
        for account in accounts where account.id != reference.id {
            if !credentials.contains(account.id) {
                excluded.append(Excluded(account: account, reason: .noSignIn))
            } else if !AccountLibrary.includes(backupChoice, account) {
                excluded.append(Excluded(account: account, reason: .leftOutOfBackups))
            } else if !account.storageChecked {
                excluded.append(Excluded(account: account, reason: .storageNotChecked))
            } else {
                targets.append(account)
            }
        }
        let on = targets.filter { !switchedOff.contains($0.id) }
        let noneLeft: Blocked = targets.isEmpty ? .noTarget : .allSwitchedOff
        let blocked: Blocked? = credentials.contains(reference.id) ? (on.isEmpty ? noneLeft : nil) : .referenceSignedOut
        return Result(reference: reference, eligible: targets, targets: on, excluded: excluded, blocked: blocked)
    }
}

/// Where a Replicate run stands. Pure: the controller moves it, the view
/// reads it, and the one rule that matters is `confirmsRemovals`.
public struct ReplicateRunState: Equatable, Sendable {
    public enum Failure: Equatable, Sendable {
        case stopped
        case message(String)
    }

    public enum Phase: Equatable, Sendable {
        case idle
        /// Snapshots and plans: nothing is written to any account.
        case reading
        case planned
        case applying
        /// The target read again after the copy, and planned once more.
        case verifying
        case finished
        case failed(Failure)
    }

    public private(set) var phase: Phase = .idle
    /// Trash removals in the current plan, by target account id.
    public private(set) var plannedRemovals: [String: Int] = [:]
    /// What the owner confirmed on each target's warning sheet: the number of
    /// items the sheet listed. A new preview clears it, so a confirmation
    /// never carries over to a different plan.
    public private(set) var confirmed: [String: Int] = [:]
    /// The ids of the target albums each plan would fill by title alone, and
    /// the set the owner confirmed for a target. Ids, never titles: two
    /// albums may share a title. A new preview clears both.
    public private(set) var plannedTitleFills: [String: Set<String>] = [:]
    public private(set) var confirmedTitleFills: [String: Set<String>] = [:]

    public init() {}

    public var isRunning: Bool {
        switch phase {
        case .reading, .applying, .verifying: true
        case .idle, .planned, .finished, .failed: false
        }
    }

    /// A preview may be started from any state that is not running.
    public var canPreview: Bool { !isRunning }
    public var canApply: Bool { phase == .planned }

    @discardableResult
    public mutating func beginReading() -> Bool {
        guard canPreview else { return false }
        plannedRemovals = [:]
        confirmed = [:]
        plannedTitleFills = [:]
        confirmedTitleFills = [:]
        phase = .reading
        return true
    }

    /// `removals`: the trash count each target's plan holds.
    public mutating func planned(removals: [String: Int], titleFills: [String: Set<String>] = [:]) {
        guard phase == .reading else { return }
        plannedTitleFills = titleFills.filter { !$0.value.isEmpty }
        plannedRemovals = removals.filter { $0.value > 0 }
        phase = .planned
    }

    /// The warning sheet's confirming action. Only for a target whose plan
    /// holds removals, and only while the plan is on screen.
    @discardableResult
    public mutating func confirmRemovals(target: String) -> Bool {
        guard phase == .planned, let count = plannedRemovals[target] else { return false }
        confirmed[target] = count
        return true
    }

    public mutating func withdrawConfirmation(target: String) {
        guard phase == .planned else { return }
        confirmed[target] = nil
    }

    /// The only place `confirm_removals: true` comes from: the owner
    /// confirmed exactly the removals this plan holds for the target.
    public func confirmsRemovals(for target: String) -> Bool {
        guard let planned = plannedRemovals[target], planned > 0 else { return false }
        return confirmed[target] == planned
    }

    /// The sheet's confirming action for albums matched by title: the albums
    /// it listed, by id, for this target and this run only.
    @discardableResult
    public mutating func confirmTitleFills(target: String) -> Bool {
        guard phase == .planned, let ids = plannedTitleFills[target] else { return false }
        confirmedTitleFills[target] = ids
        return true
    }

    public mutating func withdrawTitleFills(target: String) {
        guard phase == .planned else { return }
        confirmedTitleFills[target] = nil
    }

    /// The only place `allow_title_fills: true` comes from.
    public func confirmsTitleFills(for target: String) -> Bool {
        guard let planned = plannedTitleFills[target], !planned.isEmpty else { return false }
        return confirmedTitleFills[target] == planned
    }

    /// After a re-plan (a rate-limit hold): the confirmation holds only if
    /// every album the new plan would fill by title was on the sheet.
    /// `listed` is false when the new plan's album list could not be read: an empty
    /// set then means "unknown", never "nothing new", so nothing stays confirmed.
    public func titleFillsStillCovered(for target: String, by ids: Set<String>, listed: Bool = true) -> Bool {
        listed && ids.isSubset(of: confirmedTitleFills[target] ?? [])
    }

    @discardableResult
    public mutating func beginApplying() -> Bool {
        guard canApply else { return false }
        phase = .applying
        return true
    }

    public mutating func beginVerifying() {
        guard phase == .applying else { return }
        phase = .verifying
    }

    public mutating func finish() {
        guard phase == .verifying else { return }
        phase = .finished
    }

    /// Back to the start (another reference was chosen, so the plan on
    /// screen no longer describes anything); never while running.
    public mutating func reset() {
        guard !isRunning else { return }
        phase = .idle
        plannedRemovals = [:]
        confirmed = [:]
        plannedTitleFills = [:]
        confirmedTitleFills = [:]
    }

    /// A run that ends early. After it a preview starts again from nothing.
    public mutating func fail(_ failure: Failure) {
        guard isRunning else { return }
        phase = .failed(failure)
    }
}

/// Download and upload speed over the last ten seconds, from the bridge's
/// running byte counts (`replicate_progress` at most twice a second).
public struct ReplicateRateMeter: Equatable, Sendable {
    public static let window: TimeInterval = 10

    private struct Mark: Equatable, Sendable {
        let at: Date
        let down: Int64
        let up: Int64
    }

    private var marks: [Mark] = []

    public init() {}

    public mutating func record(down: Int64, up: Int64, at now: Date) {
        marks.append(Mark(at: now, down: down, up: up))
        while marks.count > 2, marks[1].at <= now.addingTimeInterval(-Self.window) { marks.removeFirst() }
    }

    public mutating func reset() { marks = [] }

    /// Bytes per second down and up; nil until two readings a second apart.
    public func rates() -> (down: Double, up: Double)? {
        guard let first = marks.first, let last = marks.last else { return nil }
        let span = last.at.timeIntervalSince(first.at)
        guard span >= 1 else { return nil }
        return (Double(max(0, last.down - first.down)) / span, Double(max(0, last.up - first.up)) / span)
    }

    public var downDescription: String? { rates().map { ThroughputMeter.speed($0.down) } }
    public var upDescription: String? { rates().map { ThroughputMeter.speed($0.up) } }

    /// "12.3 MB/s down, 4.1 MB/s up"; nil before a rate exists.
    public var description: String? {
        rates().map { "\(ThroughputMeter.speed($0.down)) down, \(ThroughputMeter.speed($0.up)) up" }
    }
}
