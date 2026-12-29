import Foundation

/// What a run is doing that has no item count of its own.
public enum RunActivity: Equatable, Sendable {
    case readingWhatsApp, archiving
}

/// The words for a run in progress.
public enum RunWording {
    public static func progress(done: Int, total: Int, activity: RunActivity?) -> String {
        switch activity {
        case .readingWhatsApp: "Reading WhatsApp"
        case .archiving: "Archiving"
        case nil: total == 0 ? "Checking for new items" : "\(done.formatted()) of \(total.formatted())"
        }
    }

    /// The line under an account, nil when no run concerns it.
    public static func accountLine(isActive: Bool, counts: (done: Int, total: Int)?, activity: RunActivity?) -> String? {
        guard isActive, let counts else { return nil }
        let line = progress(done: counts.done, total: counts.total, activity: activity)
        return activity == nil && counts.total > 0 ? "Backing up \u{00B7} " + line : line
    }
}
