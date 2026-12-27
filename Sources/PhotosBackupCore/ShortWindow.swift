import Foundation

/// What a window of about half a minute may start: an app refresh task, or
/// the iOS "Back Up Photos" action with the app not in front. A batch is
/// committed only once all of it is up, so one that cannot finish in the
/// window is sent for nothing.
public enum ShortWindow {
    public enum Media: Sendable { case photo, raw, video }

    /// Apple gives a refresh task "up to 30 seconds" ("Choosing Background
    /// Strategies for Your App", read 2026-12-27). No uplink was measured
    /// (2026-12-28): this is 20 of those seconds at an assumed 1 MB/s, the
    /// rest left to export, hash and commit.
    public static let byteBudget: Int64 = 20_000_000
    /// One commit batch.
    public static let itemLimit = 20

    /// The likely size of an item before it is exported: PhotoKit publishes
    /// no size, only dimensions and duration. Rates chosen to sit above HEIC
    /// and HEVC camera files (2026-12-28, not measured). A ProRes video is
    /// far larger; a run it cuts off is caught by ScheduleMarks.cutOff.
    public static func estimate(_ media: Media, pixels: Int, seconds: Double) -> Int64 {
        switch media {
        case .photo: max(200_000, Int64(pixels) / 2)
        case .raw: max(200_000, Int64(pixels) * 2)
        case .video: max(200_000, Int64(max(1, seconds) * Double(pixels) * 0.8))
        }
    }

    /// What each item costs a run: its size once for every account that
    /// wants it, since each is sent its own copy.
    /// - Parameter wanted: what each account would be sent.
    public static func cost(_ wanted: [[String]], sizes: [String: Int64]) -> [Int64] {
        var copies: [String: Int64] = [:]
        for id in wanted.flatMap({ $0 }) { copies[id, default: 0] += 1 }
        return copies.compactMap { id, count in sizes[id].map { $0 * count } }
    }

    public static func fits(_ sizes: [Int64]) -> Bool {
        sizes.count <= itemLimit && sizes.reduce(0, +) <= byteBudget
    }

    /// A refresh task starts a run only for something that fits, and nothing
    /// after a run that was cut off until one has ended by itself.
    public static func refreshMayStart(_ sizes: [Int64], unfinished: RunTrigger?) -> Bool {
        unfinished == nil && !sizes.isEmpty && fits(sizes)
    }
}
