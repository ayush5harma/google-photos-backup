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
    /// owed: what the iOS app asked before there was a schedule, so a run
    /// that was just cut short is not asked for again at once.
    public static let shortestWait: TimeInterval = 15 * 60

    public var title: String {
        switch self {
        case .throughTheDay: "Through the day"
        case let .every(hours): "Every \(hours) hours"
        case .daily: "Once a day at"
        }
    }

    public func isDue(now: Date, lastRun: Date?, chosen: Date? = nil, calendar: Calendar = .current) -> Bool {
        nextRun(after: now, lastRun: lastRun, chosen: chosen, calendar: calendar) <= now
    }

    /// When the next run is due; `now` when one is due already.
    /// - Parameters:
    ///   - lastRun: when the last automatic run started.
    ///   - chosen: when this choice was made (ScheduleMarks).
    ///
    /// A time of day that passed with no run started since is owed until one
    /// is, however late; missed days leave one run owed, not one each.
    public func nextRun(after now: Date, lastRun: Date?, chosen: Date? = nil, calendar: Calendar = .current) -> Date {
        // A mark after `now` means the clock was set back. Counting from it
        // would stop backups for as long as the clock had been wrong.
        let lastRun = lastRun.flatMap { $0 <= now ? $0 : nil }
        let chosen = chosen.flatMap { $0 <= now ? $0 : nil }
        switch self {
        case .throughTheDay:
            return now
        case let .every(hours):
            guard let lastRun else { return now }
            // Elapsed time, not wall-clock time: a daylight-saving change
            // neither shortens nor stretches the interval.
            return max(now, lastRun.addingTimeInterval(TimeInterval(hours) * 3600))
        case let .daily(hour, minute):
            // The times up to here are settled: run for, or past when chosen.
            guard let settled = [lastRun, chosen].compactMap({ $0 }).max() else { return now }
            let today = calendar.startOfDay(for: now)
            func occurrence(_ days: Int) -> Date {
                let day = calendar.date(byAdding: .day, value: days, to: today) ?? today
                // A time the clocks skip becomes the next there is; one they
                // repeat counts the first time only.
                return calendar.nextDate(after: day.addingTimeInterval(-1),
                                         matching: DateComponents(hour: hour, minute: minute, second: 0),
                                         matchingPolicy: .nextTime, repeatedTimePolicy: .first) ?? day
            }
            let todays = occurrence(0)
            if settled < (todays <= now ? todays : occurrence(-1)) { return now }
            return todays > now ? todays : occurrence(1)
        }
    }

    /// The earliest start to ask of the system for the next background run.
    public func requestDate(after now: Date, lastRun: Date?, chosen: Date? = nil, calendar: Calendar = .current) -> Date {
        let next = nextRun(after: now, lastRun: lastRun, chosen: chosen, calendar: calendar)
        return next > now ? next : now.addingTimeInterval(Self.shortestWait)
    }

    /// Whether a run with this trigger may start. A run a person asked for,
    /// by hand or through an action they set up, is never held; in the timed
    /// choices a change in Photos starts nothing.
    public func allows(_ trigger: RunTrigger, now: Date, lastRun: Date?, chosen: Date? = nil,
                       calendar: Calendar = .current) -> Bool {
        guard self != .throughTheDay else { return true }
        switch trigger {
        case .manual, .picker, .albumSelected, .signIn, .automation, .retry, .shortcut: return true
        case .libraryChange: return false
        case .launch, .timer, .wake, .conditions, .schedule, .background:
            return isDue(now: now, lastRun: lastRun, chosen: chosen, calendar: calendar)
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
