import Foundation

/// How fast a run's uploads are going, all of them together, fed from the
/// sent-byte counts of each PUT. ThroughputMeter does the arithmetic.
public final class UplinkMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var meter = ThroughputMeter()

    public init() {}

    public func sent(_ id: String, total: Int64, at now: Date = Date()) {
        lock.withLock { meter.sent(id: id, total: total, at: now) }
    }

    public func finished(_ id: String, at now: Date = Date()) {
        lock.withLock { meter.finished(id: id, at: now) }
    }

    public var bytesSent: Int64 { lock.withLock { meter.bytesSent } }

    /// Over the last half minute; nil until five seconds of it were seen.
    public func bytesPerSecond(at now: Date = Date()) -> Double? {
        lock.withLock { meter.bytesPerSecond(at: now) }
    }
}
