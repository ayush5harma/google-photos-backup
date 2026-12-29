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

    /// The line about the link under a run's progress, nil when nothing is
    /// being uploaded. A phone on 2026-12-29 sent a whole run over mobile
    /// data at about 100 KB/s and the app said nothing of either.
    public static func link(isRunning: Bool, total: Int, activity: RunActivity?, network: NetworkConditions?,
                            bytesPerSecond: Double?) -> String? {
        guard isRunning, activity == nil, total > 0 else { return nil }
        let mobile = network.map { $0.expensive || $0.interface == .cellular } ?? false
        let speed = bytesPerSecond.map(speed)
        guard mobile else { return speed }
        guard let speed else { return "Backing up over mobile data" }
        return "Backing up over mobile data, \(speed)"
    }

    /// Kilobytes below a megabyte a second: the slow link must not read as
    /// "0.0 MB/s".
    static func speed(_ bytesPerSecond: Double) -> String {
        let kilobytes = (bytesPerSecond / 1000).rounded()
        return kilobytes < 1000 ? "\(Int(kilobytes)) KB/s" : ThroughputMeter.speed(bytesPerSecond)
    }

    /// The line under an account, nil when no run concerns it.
    public static func accountLine(isActive: Bool, counts: (done: Int, total: Int)?, activity: RunActivity?) -> String? {
        guard isActive, let counts else { return nil }
        let line = progress(done: counts.done, total: counts.total, activity: activity)
        return activity == nil && counts.total > 0 ? "Backing up \u{00B7} " + line : line
    }
}
