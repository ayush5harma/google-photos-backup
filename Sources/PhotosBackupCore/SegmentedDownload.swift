import Foundation

// The rules of the update's download that need no network and no file.
//
// GitHub's release download host limits each connection (measured 2026-12-27
// on a home line: 8 to 45 KB/s for one, where another host gave 5 MB/s on the
// same link at the same time; eight ranges together 224 KB/s), so the disk
// image is asked for in several parts at once.

public enum SegmentedDownload {
    public static let maxParts = 8
    private static let smallestPart: Int64 = 1 << 20

    /// `size` bytes as ranges, in order: up to eight, none under 1 MiB unless
    /// the file itself is.
    public static func parts(of size: Int64) -> [Range<Int64>] {
        guard size > 0 else { return [] }
        let count = min(max(size / smallestPart, 1), Int64(maxParts))
        // Not size * index / count: a size near the top of Int64 would overflow.
        let (length, longer) = size.quotientAndRemainder(dividingBy: count)
        return (0..<count).map { index in
            let start = index * length + min(index, longer)
            return start..<(start + length + (index < longer ? 1 : 0))
        }
    }

    /// What to do with the answer to a request for part of the file.
    public enum Answer: Equatable, Sendable {
        /// The bytes asked for, of the file GitHub listed: write them.
        case part
        /// This host gives no parts: read the file in one stream.
        case oneStream
        case refused(retry: Bool)
    }

    /// A server's own fault (500 and up) may pass; anything else, a rate
    /// limit among them, is not asked again until the person presses Update.
    public static func answer(status: Int, contentRange: String?, from: Int64, size: Int64) -> Answer {
        if status == 200 { return .oneStream }
        guard status == 206 else { return .refused(retry: status >= 500) }
        // "bytes 100-199/5000"
        let fields = (contentRange ?? "").split(separator: " ")
        guard fields.count == 2, fields[0] == "bytes" else { return .refused(retry: false) }
        let rangeAndTotal = fields[1].split(separator: "/", omittingEmptySubsequences: false)
        guard rangeAndTotal.count == 2,
              let first = rangeAndTotal[0].split(separator: "-").first.flatMap({ Int64($0) }), first == from
        else { return .refused(retry: false) }
        // A length the host does not know cannot be checked against the one listed.
        if rangeAndTotal[1] == "*" { return .oneStream }
        return Int64(rangeAndTotal[1]) == size ? .part : .refused(retry: false)
    }
}

/// How many bytes of each part are on disk, kept beside the file so that a
/// download cut off (the app quitting, the connection dropping) goes on from
/// there.
public struct DownloadRecord: Codable, Equatable, Sendable {
    /// No release file comes near this; a record naming more is not believed.
    public static let cap: Int64 = 300 * 1024 * 1024

    public var sha256: String
    public var size: Int64
    public var have: [Int64]

    public init(sha256: String, size: Int64, have: [Int64]) {
        (self.sha256, self.size, self.have) = (sha256, size, have)
    }

    /// The counts to go on from, or nil to start clean: the record must be of
    /// this very file, and the file on disk must hold what it says.
    public static func resume(_ data: Data, sha256: String, size: Int64, onDisk: Int64) -> [Int64]? {
        // Eight counts need far less; the cap keeps a damaged file from being read as JSON.
        guard data.count <= 4096, size > 0, size <= cap,
              let record = try? JSONDecoder().decode(DownloadRecord.self, from: data),
              record.sha256.caseInsensitiveCompare(sha256) == .orderedSame, record.size == size else { return nil }
        let parts = SegmentedDownload.parts(of: size)
        guard record.have.count == parts.count else { return nil }
        for (part, have) in zip(parts, record.have) {
            guard have >= 0, have <= part.upperBound - part.lowerBound,
                  have == 0 || part.lowerBound + have <= onDisk else { return nil }
        }
        return record.have
    }
}

/// When one part is asked for again, and when the download is given up: after
/// it has failed five times running and no part received a byte in between.
/// Counting one part's own bytes alone ended downloads that were going well
/// (measured 2026-12-27 on Android: new connections timed out for minutes
/// while the open ones delivered megabytes).
public struct PartRetry: Sendable {
    private var failures = 0
    private var seen: Int64

    /// `received` is what all the parts together hold.
    public init(received: Int64) { seen = received }

    /// Seconds to wait before the next try, or nil to give up.
    public mutating func failed(received: Int64) -> Int? {
        failures = received > seen ? 0 : failures + 1
        seen = received
        return failures >= 5 ? nil : 1 << max(failures - 1, 0)
    }
}

/// Which byte counts are passed on: only rising ones, a few a second.
public struct DownloadProgress: Sendable {
    private var shown: Int64 = -1
    private var at: ContinuousClock.Instant?

    public init() {}

    public mutating func shows(_ bytes: Int64, at now: ContinuousClock.Instant, always: Bool = false) -> Bool {
        guard bytes > shown else { return false }
        if !always, let at, now - at < .milliseconds(250) { return false }
        (shown, at) = (bytes, now)
        return true
    }
}
