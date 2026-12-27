import Foundation

/// How often automatic backups run: the "When" setting. Decided here rather
/// than in an app so that the Mac app can offer the same choices later.
public enum BackupSchedule: Hashable, Sendable {
    /// Every chance there is: what the apps did before there was a choice.
    case throughTheDay
    case every(hours: Int)
    case daily(hour: Int, minute: Int)

    public static let intervals = [3, 6, 12]
    /// The wait asked of the system before a background run that is already
    /// owed, when a background task asks as it starts: what the iOS app
    /// asked before there was a schedule, so a wake that starts nothing does
    /// not ask for the next one at once. A run that is cut off asks for time
    /// with no wait (BackgroundCoordinator.scheduleProcessing).
    public static let shortestWait: TimeInterval = 15 * 60

    public var title: String {
        switch self {
        case .throughTheDay: "Through the day"
        case let .every(hours): "Every \(hours) hours"
        case .daily: "Once a day at"
        }
    }

    /// The one time a timed choice waits for. The Android app carries the
    /// same rule (domain/BackupSchedule.kt, 2026-12-27), so a change here is
    /// a change there.
    ///
    /// Set when the choice is made and moved on by each automatic run's
    /// start. Once it has passed it stands until a run starts, also after
    /// midnight, and missed times do not add up.
    /// - Parameters:
    ///   - lastRun: when the last automatic run started.
    ///   - aimedAt: the time kept (ScheduleMarks).
    /// - Returns: nil through the day, which waits for none.
    public func slot(now: Date, lastRun: Date?, aimedAt: Date?, calendar: Calendar = .current) -> Date? {
        guard self != .throughTheDay else { return nil }
        // A start after `now` means the clock was set back, and counts as
        // none: waiting on it would stop backups for as long as the clock had
        // been wrong. A kept time still to come is worked out again.
        let last = lastRun.flatMap { $0 <= now ? $0 : nil }
        if let aimedAt, aimedAt <= now, last.map({ $0 <= aimedAt }) ?? true { return aimedAt }
        switch self {
        case .throughTheDay:
            return nil
        case let .every(hours):
            // Elapsed time, not wall-clock time: a daylight-saving change
            // neither shortens nor stretches the interval.
            return last.map { max(now, $0.addingTimeInterval(TimeInterval(hours) * 3600)) } ?? now
        case let .daily(hour, minute):
            let today = calendar.startOfDay(for: now)
            func time(_ days: Int) -> Date {
                let day = calendar.date(byAdding: .day, value: days, to: today) ?? today
                // A time the clocks skip comes out as far past the gap as it
                // was into it, and one they repeat as the first of the two.
                return calendar.nextDate(after: day.addingTimeInterval(-1),
                                         matching: DateComponents(hour: hour, minute: minute, second: 0),
                                         matchingPolicy: .nextTimePreservingSmallerComponents,
                                         repeatedTimePolicy: .first) ?? day
            }
            let todays = time(0)
            return todays > now ? todays : time(1)
        }
    }

    public func isDue(now: Date, lastRun: Date?, aimedAt: Date?, calendar: Calendar = .current) -> Bool {
        slot(now: now, lastRun: lastRun, aimedAt: aimedAt, calendar: calendar).map { $0 <= now } ?? true
    }

    /// The earliest moment, `now` or later, at which a run is due.
    public func nextRun(after now: Date, lastRun: Date?, aimedAt: Date?, calendar: Calendar = .current) -> Date {
        slot(now: now, lastRun: lastRun, aimedAt: aimedAt, calendar: calendar).map { max(now, $0) } ?? now
    }

    /// The time to keep once an automatic run has started at `start`.
    public func after(_ start: Date, calendar: Calendar = .current) -> Date? {
        slot(now: start, lastRun: start, aimedAt: nil, calendar: calendar)
    }

    /// The earliest start to ask of the system for the next background run.
    public func requestDate(after now: Date, lastRun: Date?, aimedAt: Date?, calendar: Calendar = .current) -> Date {
        let next = nextRun(after: now, lastRun: lastRun, aimedAt: aimedAt, calendar: calendar)
        return next > now ? next : now.addingTimeInterval(Self.shortestWait)
    }

    /// Whether a run with this trigger may start. A run a person asked for,
    /// by hand or through an action they set up, is never held; in the timed
    /// choices a change in Photos starts nothing.
    public func allows(_ trigger: RunTrigger, now: Date, lastRun: Date?, aimedAt: Date?,
                       calendar: Calendar = .current) -> Bool {
        guard self != .throughTheDay else { return true }
        switch trigger {
        case .manual, .picker, .albumSelected, .signIn, .automation, .retry, .shortcut: return true
        case .libraryChange: return false
        case .launch, .timer, .wake, .conditions, .schedule, .background:
            return isDue(now: now, lastRun: lastRun, aimedAt: aimedAt, calendar: calendar)
        }
    }
}

/// Stored as one word ("throughTheDay", "every-6", "daily-22-0"). A word this
/// build does not know reads as the default: the settings are one blob, and a
/// decoding error here would lose every other setting in it.
extension BackupSchedule: Codable {
    public init(from decoder: Decoder) throws {
        let word = try decoder.singleValueContainer().decode(String.self)
        let parts = word.split(separator: "-")
        let numbers = parts.dropFirst().compactMap { Int($0) }
        switch (parts.first, numbers.count) {
        case ("every", 1) where numbers[0] > 0:
            self = .every(hours: numbers[0])
        case ("daily", 2) where (0..<24).contains(numbers[0]) && (0..<60).contains(numbers[1]):
            self = .daily(hour: numbers[0], minute: numbers[1])
        default:
            self = .throughTheDay
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .throughTheDay: try container.encode("throughTheDay")
        case let .every(hours): try container.encode("every-\(hours)")
        case let .daily(hour, minute): try container.encode("daily-\(hour)-\(minute)")
        }
    }
}
