import Foundation

/// What "When" is measured against, kept by each app.
public struct ScheduleMarks: Codable, Equatable, Sendable {
    /// When the last automatic run started.
    public private(set) var lastRun: Date?
    /// The time waited for; kept, so that one which passed is still known.
    public private(set) var aimedAt: Date?

    public init() {}

    /// A run that takes the albums started; one that finds nothing to send
    /// counts too. A run a person started does not count.
    public mutating func started(_ trigger: RunTrigger, at date: Date, schedule: BackupSchedule,
                                 calendar: Calendar = .current) {
        guard trigger.isAutomatic else { return }
        lastRun = date
        aimedAt = schedule.after(date, calendar: calendar)
    }

    public mutating func keep(_ schedule: BackupSchedule, now: Date, calendar: Calendar = .current) {
        aimedAt = schedule.slot(now: now, lastRun: lastRun, aimedAt: aimedAt, calendar: calendar)
    }

    /// "When" changed, or automatic backups were turned off.
    public mutating func forget() { aimedAt = nil }

    /// A run that has to go again is due from now.
    public mutating func owe(at date: Date) { aimedAt = date }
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
