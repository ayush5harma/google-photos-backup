import Foundation

/// What one account is to take of a hand-picked selection.
public struct PickTarget: Equatable, Sendable {
    public let account: String
    public let assetIDs: [String]

    public init(account: String, assetIDs: [String]) {
        self.account = account
        self.assetIDs = assetIDs
    }
}

extension BackupPlanner {
    /// Which accounts a Choose Photos selection goes to, and what each still
    /// lacks of it.
    ///
    /// - Parameters:
    ///   - primary: takes every item, left out of backups or not, as on the
    ///     Mac; nil when it cannot run.
    ///   - others: the accounts a backup goes to ("Back up to").
    ///   - restricted: items hidden in Photos, or that PhotoKit would not
    ///     show this app and so may be hidden: the primary's alone, because a
    ///     hidden photo never goes to any other account.
    public static func pickTargets(_ assetIDs: [String], restricted: Set<String>, primary: String?, others: [String],
                                   record: (String) -> BackupState?) -> [PickTarget] {
        var seen = Set<String>()
        let unique = assetIDs.filter { seen.insert($0).inserted }
        let accounts = [primary].compactMap { $0 } + others.filter { $0 != primary }
        return accounts.compactMap { account in
            let state = record(account)
            let ids = unique.filter { (account == primary || !restricted.contains($0)) && state?.uploaded[$0] == nil }
            return ids.isEmpty ? nil : PickTarget(account: account, assetIDs: ids)
        }
    }
}

/// The hand-picked photos still to upload, account by account, and which of
/// them the run going on has planned. Kept in memory only, as the Mac keeps
/// its picks: the picker's files do not outlive the launch.
public struct PickQueue: Equatable, Sendable {
    private var waiting: [String: [String]] = [:]
    private var planned: [String: Set<String>] = [:]

    public init() {}

    public var isEmpty: Bool { waiting.isEmpty }
    /// The accounts something waits for.
    public var accounts: Set<String> { Set(waiting.keys) }

    public func ids(for account: String) -> [String] { waiting[account] ?? [] }
    public func contains(_ id: String, for account: String) -> Bool { waiting[account]?.contains(id) == true }
    public func isWaiting(_ id: String) -> Bool { waiting.values.contains { $0.contains(id) } }

    /// Chosen again counts as new, whatever a run did with it before.
    public mutating func add(_ assetIDs: [String], for account: String) {
        var ids = waiting[account] ?? []
        var known = Set(ids)
        ids += assetIDs.filter { known.insert($0).inserted }
        if !ids.isEmpty { waiting[account] = ids }
        planned[account]?.subtract(assetIDs)
    }

    public mutating func runStarted() {
        planned = [:]
    }

    /// What a pass sends this account: everything waiting but `excluding`.
    public mutating func plan(for account: String, excluding: Set<String>) -> [String] {
        let ids = ids(for: account).filter { !excluding.contains($0) }
        if !ids.isEmpty { planned[account, default: []].formUnion(ids) }
        return ids
    }

    public mutating func drop(for account: String, where done: (String) -> Bool) {
        let rest = ids(for: account).filter { !done($0) }
        waiting[account] = rest.isEmpty ? nil : rest
    }

    public mutating func keep(accounts: Set<String>) {
        waiting = waiting.filter { accounts.contains($0.key) }
    }

    public mutating func removeAll() {
        waiting = [:]
        planned = [:]
    }

    /// Whether one more run is worth starting: something waits, for an
    /// account that can run, that this run never planned (chosen while it was
    /// ending, or for an account it did not go to). What it planned and did
    /// not send waits for a run someone asks for, so a halted account can
    /// never restart the engine by itself.
    public func hasUnplanned(among runnable: some Sequence<String>) -> Bool {
        runnable.contains { account in
            ids(for: account).contains { planned[account]?.contains($0) != true }
        }
    }
}
