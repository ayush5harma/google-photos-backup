import Foundation

/// What "When" is measured against, kept by each app.
public struct ScheduleMarks: Codable, Equatable, Sendable {
    /// When the last automatic run started.
    public private(set) var lastRun: Date?
    /// The time waited for; kept, so that one which passed is still known.
    public private(set) var aimedAt: Date?
    /// What started the run over the albums that has not ended by itself:
    /// still set at launch, or after iOS took the time back, it was cut off.
    /// Reads as a person's once a changed "When" has let go of it.
    public private(set) var unfinished: RunTrigger?
    /// The time a debt replaced, to go back to once something has run.
    private var debt: Debt?

    private struct Debt: Codable, Equatable, Sendable { var slot: Date? }

    public init() {}

    /// A run that takes the albums started; one that finds nothing to send
    /// counts too. A run a person started does not move the time.
    public mutating func started(_ trigger: RunTrigger, at date: Date, schedule: BackupSchedule,
                                 calendar: Calendar = .current) {
        unfinished = trigger
        guard trigger.isAutomatic else { return }
        lastRun = date
        aimedAt = schedule.after(date, calendar: calendar)
        debt = nil
    }

    /// The run ended by itself, or the person stopped it.
    /// - Parameter settled: it got through every account or was stopped, so
    ///   nothing is owed any more.
    public mutating func ended(settled: Bool = true) {
        unfinished = nil
        guard settled else { return }
        if let debt { aimedAt = debt.slot }
        debt = nil
    }

    /// iOS took the time back, or the app died with the run going. An
    /// automatic run is then due again; one a person started is not.
    public mutating func cutOff(at date: Date) {
        if unfinished?.isAutomatic == true { owe(at: date) }
    }

    /// Whether the next background request names no earliest time: a timed
    /// backup is owed, or an automatic run is going that iOS may suspend
    /// without saying so. "Through the day" asks as it always has.
    public func wantsTimeNow(_ schedule: BackupSchedule) -> Bool {
        schedule != .throughTheDay && (debt != nil || unfinished?.isAutomatic == true)
    }

    public mutating func keep(_ schedule: BackupSchedule, now: Date, calendar: Calendar = .current) {
        aimedAt = schedule.slot(now: now, lastRun: lastRun, aimedAt: aimedAt, calendar: calendar)
    }

    /// "When" changed, or automatic backups were turned off.
    public mutating func forget() {
        aimedAt = nil
        debt = nil
        // A run from before the change owes nothing under the new choice.
        if unfinished?.isAutomatic == true { unfinished = .manual }
    }

    /// A backup that has to go is due from now.
    public mutating func owe(at date: Date) {
        if debt == nil { debt = Debt(slot: aimedAt) }
        aimedAt = date
    }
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
