import Foundation

/// Where a run's time goes. Added 2026-12-29 after an iPhone run sent about
/// 100 KB/s on mobile data and nothing in the app could say which part was
/// slow. A phase's seconds are wall time while at least one piece of work in
/// it is going, so eight uploads at once for a second count one second.
/// Phases run side by side and so do not add up to the run's time.
public struct RunTiming: Equatable, Sendable {
    public enum Phase: String, CaseIterable, Sendable {
        case export
        case hash
        /// Preparation held back because the uploads had made no room.
        case waitForUploads = "wait_uploads"
        /// An account with nothing prepared to send.
        case waitForPreparation = "wait_prepare"
        case upload
        case commit
        case album
    }

    /// The run so far, or the difference between two such readings.
    public struct Totals: Equatable, Sendable {
        public var items: Int
        public var bytes: Int64
        public var seconds: [Phase: TimeInterval]

        public func milliseconds(_ phase: Phase) -> Int { Int(((seconds[phase] ?? 0) * 1000).rounded()) }

        public func since(_ earlier: Totals) -> Totals {
            Totals(items: items - earlier.items, bytes: bytes - earlier.bytes,
                   seconds: seconds.merging(earlier.seconds) { now, before in now - before })
        }
    }

    private var items = 0
    private var bytes: Int64 = 0
    private var finished: [Phase: TimeInterval] = [:]
    private var working: [Phase: Int] = [:]
    private var opened: [Phase: ContinuousClock.Instant] = [:]

    public init() {}

    public mutating func begin(_ phase: Phase, at now: ContinuousClock.Instant) {
        if working[phase, default: 0] == 0 { opened[phase] = now }
        working[phase, default: 0] += 1
    }

    public mutating func end(_ phase: Phase, at now: ContinuousClock.Instant) {
        guard working[phase, default: 0] > 0 else { return }
        working[phase, default: 0] -= 1
        guard working[phase] == 0, let since = opened.removeValue(forKey: phase) else { return }
        finished[phase, default: 0] += Self.seconds(since, now)
    }

    /// Items Google confirmed, and the bytes of those that had to be sent.
    public mutating func sent(items count: Int, bytes size: Int64) {
        items += count
        bytes += size
    }

    public func totals(at now: ContinuousClock.Instant) -> Totals {
        var seconds = finished
        for (phase, since) in opened { seconds[phase, default: 0] += Self.seconds(since, now) }
        return Totals(items: items, bytes: bytes, seconds: seconds)
    }

    /// The log line: `name=number` pairs and nothing else, so that it can be
    /// logged as public. No name, id or address can reach it.
    public static func line(_ totals: Totals, parallel: Int, accounts: Int, network: NetworkConditions?) -> String {
        var fields = ["items=\(totals.items)", "bytes=\(totals.bytes)"]
        fields += Phase.allCases.map { "\($0.rawValue)_ms=\(totals.milliseconds($0))" }
        let flag = { (value: Bool) in value ? 1 : 0 }
        fields += ["parallel=\(parallel)", "accounts=\(accounts)",
                   "wifi=\(flag(network.map { $0.interface == .wifi && !$0.expensive } ?? false))",
                   "mobile=\(flag(network?.expensive ?? false))",
                   "constrained=\(flag(network?.constrained ?? false))"]
        return fields.joined(separator: " ")
    }

    private static func seconds(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> TimeInterval {
        let parts = from.duration(to: to).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

/// One run's RunTiming, fed from whichever thread does the work.
public final class RunTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var timing = RunTiming()

    public init() {}

    public func begin(_ phase: RunTiming.Phase) { lock.withLock { timing.begin(phase, at: .now) } }
    public func end(_ phase: RunTiming.Phase) { lock.withLock { timing.end(phase, at: .now) } }
    public func sent(items: Int, bytes: Int64) { lock.withLock { timing.sent(items: items, bytes: bytes) } }
    public func totals() -> RunTiming.Totals { lock.withLock { timing.totals(at: .now) } }
}

/// A client that puts each request's time under uploading, committing or
/// filing albums, and meters what each upload sends.
public struct TimedUploader: GooglePhotosUploading {
    private let client: any GooglePhotosUploading
    private let timer: RunTimer
    private let meter: UplinkMeter?

    public init(_ client: any GooglePhotosUploading, timer: RunTimer, meter: UplinkMeter? = nil) {
        self.client = client
        self.timer = timer
        self.meter = meter
    }

    public func findRemoteMedia(sha1: Data) async throws(GooglePhotosError) -> String? {
        timer.begin(.upload)
        defer { timer.end(.upload) }
        return try await client.findRemoteMedia(sha1: sha1)
    }

    public func upload(file: URL, fileName: String, sha1: Data, timestamp: Date,
                       progress: (@Sendable (Int64) -> Void)?) async throws(GooglePhotosError) -> UploadedFile {
        timer.begin(.upload)
        defer { timer.end(.upload) }
        guard let meter else {
            return try await client.upload(file: file, fileName: fileName, sha1: sha1, timestamp: timestamp, progress: progress)
        }
        let id = UUID().uuidString
        defer { meter.finished(id) }
        return try await client.upload(file: file, fileName: fileName, sha1: sha1, timestamp: timestamp) { total in
            meter.sent(id, total: total)
            progress?(total)
        }
    }

    public func commit(_ files: [UploadedFile], quality: UploadQuality) async throws(GooglePhotosError) -> [String?] {
        timer.begin(.commit)
        defer { timer.end(.commit) }
        return try await client.commit(files, quality: quality)
    }

    public func commitOne(_ file: UploadedFile, quality: UploadQuality) async throws(GooglePhotosError) -> String {
        timer.begin(.commit)
        defer { timer.end(.commit) }
        return try await client.commitOne(file, quality: quality)
    }

    public func createAlbum(name: String, mediaKeys: [String]) async throws(GooglePhotosError) -> String {
        timer.begin(.album)
        defer { timer.end(.album) }
        return try await client.createAlbum(name: name, mediaKeys: mediaKeys)
    }

    public func addToAlbum(_ albumKey: String, mediaKeys: [String]) async throws(GooglePhotosError) {
        timer.begin(.album)
        defer { timer.end(.album) }
        try await client.addToAlbum(albumKey, mediaKeys: mediaKeys)
    }

    public func archive(dedupKeys: [String]) async throws(GooglePhotosError) {
        timer.begin(.album)
        defer { timer.end(.album) }
        try await client.archive(dedupKeys: dedupKeys)
    }

    public func hasOriginalDownload(mediaKey: String) async throws(GooglePhotosError) -> Bool {
        timer.begin(.album)
        defer { timer.end(.album) }
        return try await client.hasOriginalDownload(mediaKey: mediaKey)
    }
}
