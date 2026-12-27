import Foundation

/// What "When" is measured against, kept by each app. The Android app follows
/// the same rule.
public struct ScheduleMarks: Codable, Equatable, Sendable {
    /// When the last automatic run started. A run a person started does not
    /// count as the scheduled one.
    public private(set) var lastRun: Date?
    /// When the choice was last changed: a time of day already past then is
    /// not owed.
    public private(set) var chosen: Date?
    /// A backup the system ended before it was through.
    public private(set) var isCutShort = false

    public init() {}

    /// A run that takes the albums started.
    public mutating func started(_ trigger: RunTrigger, at date: Date) {
        guard trigger.isAutomatic else { return }
        lastRun = date
        isCutShort = false
    }

    public mutating func chose(at date: Date) {
        chosen = date
        isCutShort = false
    }

    public mutating func cutShort() { isCutShort = true }

    /// A backup went through to the end, or the person stopped it.
    public mutating func finished() { isCutShort = false }

    /// What BackupSchedule is given: nothing while a backup is cut short,
    /// which makes it due.
    public var countedRun: Date? { isCutShort ? nil : lastRun }
    public var countedChoice: Date? { isCutShort ? nil : chosen }
}

/// The "When" choice as picked and not yet saved. "Once a day at", and a
/// change of its time, waits to be confirmed; any other choice is saved as it
/// is picked.
public struct ScheduleDraft: Equatable, Sendable {
    public private(set) var pending: BackupSchedule?

    public init() {}

    public func shown(saved: BackupSchedule) -> BackupSchedule { pending ?? saved }

    /// - Returns: the choice to save now, if any.
    public mutating func pick(_ choice: BackupSchedule, saved: BackupSchedule) -> BackupSchedule? {
        if case .daily = choice {
            pending = choice == saved ? nil : choice
            return nil
        }
        pending = nil
        return choice
    }

    /// - Returns: the confirmed choice, to save.
    public mutating func confirm() -> BackupSchedule? {
        defer { pending = nil }
        return pending
    }
}
