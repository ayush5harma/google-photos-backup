import Foundation

/// The Swift half of the line protocol documented in Bridge/gpmc_bridge.py.
public enum BridgeProtocol {
    public static let version = 1
    /// The bridge's EXIT_STOPPED; after it a serve session has ended.
    public static let stoppedStatus: Int32 = 5

    /// The kind an exit status names when no `fatal` line came before it
    /// (2 auth, 3 network, 4 request, 6 rate limit); nil for any other.
    public static func fatalKind(forExit code: Int32) -> FatalKind? {
        switch code {
        case 2: .auth
        case 3: .network
        case 4: .request
        case 6: .rateLimit
        default: nil
        }
    }
}

/// What gpmc reports to Google as the uploading device, which decides the
/// quality and whether the upload counts against the account's storage.
public enum UploadQuality: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Original quality, free: gpmc commits as a Pixel XL.
    case original
    /// Storage saver (recompressed), free: gpmc commits as a Pixel 2.
    case saver
    /// Original quality counted against the Google storage quota (Pixel 8).
    case quota

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .original: "Original quality (Pixel XL profile)"
        case .saver: "Storage saver (Pixel 2 profile)"
        case .quota: "Original quality, uses storage"
        }
    }
}

public struct BridgeItem: Codable, Equatable, Sendable {
    public let id: String
    public let path: String
    public let filename: String
    /// Skip gpmc's hash check for this file alone: Google lost the key it
    /// had for these bytes, and the check could hand that key back.
    public var force: Bool?

    public init(id: String, path: String, filename: String, force: Bool? = nil) {
        self.id = id
        self.path = path
        self.filename = filename
        self.force = force
    }
}

/// The source bytes kept in private staging while Google is asked for a
/// fresh original readback. This proof is deliberately separate from an
/// upload acknowledgement: it is the minimum needed before a connected
/// device may offer reclaim.
public struct OriginalVerificationItem: Codable, Equatable, Sendable {
    public let id: String
    public let path: String
    public let mediaKey: String
    public let expectedSHA256: String?
    public let expectedBytes: Int64?

    public init(id: String, path: String, mediaKey: String, expectedSHA256: String? = nil, expectedBytes: Int64? = nil) {
        self.id = id
        self.path = path
        self.mediaKey = mediaKey
        self.expectedSHA256 = expectedSHA256
        self.expectedBytes = expectedBytes
    }

    enum CodingKeys: String, CodingKey {
        case id, path
        case mediaKey = "media_key"
        case expectedSHA256 = "expected_sha256"
        case expectedBytes = "expected_bytes"
    }
}

/// A Google Photos album: an existing one by its media key, or a new one by
/// name. When both are set the bridge appends to `id`.
public struct AlbumTarget: Codable, Equatable, Sendable {
    public var id: String?
    public var name: String?
    /// Ask the bridge to split out keys Google no longer has instead of
    /// failing the album call; the album event then lists the keys added.
    /// The bridge tells a live album from a deleted one only by the request's
    /// own adds: until 0.6.0 this target also carried keys the album held
    /// ("probe_media_keys"), and re-adding one put back a photo the owner had
    /// taken out of a shared album by hand. An album request carries no key
    /// but the ones it adds.
    public var splitMissing: Bool?
    /// false: the bridge does not try a failed create again in place (its
    /// `retry_create`). Left out for a Photos album, which keeps the retry.
    public var retryCreate: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name
        case splitMissing = "split_missing"
        case retryCreate = "retry_create"
    }

    public init(id: String? = nil, name: String? = nil, splitMissing: Bool? = nil, retryCreate: Bool? = nil) {
        self.id = id
        self.name = name
        self.splitMissing = splitMissing
        self.retryCreate = retryCreate
    }
}

public struct BridgeRequest: Encodable, Equatable, Sendable {
    public var command: String
    public var authData: String?
    public var items: [BridgeItem]?
    public var quality: UploadQuality?
    public var threads: Int?
    public var force: Bool?
    public var timeout: Int?
    public var album: AlbumTarget?
    public var mediaKeys: [String]?
    /// archive only: URL-safe base64 of each file's SHA-1, without padding.
    public var dedupKeys: [String]?
    public var verificationItems: [OriginalVerificationItem]?
    // The Replicate commands (docs/REPLICATE.md): paths are absolute, and
    // nothing here is a credential except `sourceAuthData`, which travels in
    // the request body like `authData`.
    public var sourceAuthData: String?
    public var out: String?
    public var source: String?
    public var target: String?
    public var ledger: String?
    public var plan: String?
    public var workDir: String?
    public var scopes: ReplicateScopes?
    public var confirmRemovals: Bool?
    public var allowTitleFills: Bool?
    public var maxTempBytes: Int64?

    enum CodingKeys: String, CodingKey {
        case command, items, quality, threads, force, timeout, album
        case authData = "auth_data"
        case mediaKeys = "media_keys"
        case dedupKeys = "dedup_keys"
        case sourceAuthData = "source_auth_data"
        case out, source, target, ledger, plan, scopes
        case workDir = "work_dir"
        case confirmRemovals = "confirm_removals"
        case allowTitleFills = "allow_title_fills"
        case maxTempBytes = "max_temp_bytes"
    }

    public static let version = BridgeRequest(command: "version")

    /// The first line of a serve session: the bridge then answers one
    /// request per line, each followed by `served`, until stdin closes.
    public static let serve = BridgeRequest(command: "serve")

    public static func checkAuth(_ authData: String) -> BridgeRequest {
        BridgeRequest(command: "check-auth", authData: authData)
    }

    public static func upload(_ authData: String, items: [BridgeItem], quality: UploadQuality, threads: Int, album: AlbumTarget?) -> BridgeRequest {
        BridgeRequest(command: "upload", authData: authData, items: items, quality: quality, threads: threads, album: album)
    }

    public static func addToAlbum(_ authData: String, mediaKeys: [String], album: AlbumTarget) -> BridgeRequest {
        BridgeRequest(command: "add-to-album", authData: authData, album: album, mediaKeys: mediaKeys)
    }

    /// Takes items out of the main view; the bridge sends 500 keys a call
    /// and answers each call with `archived` or `archive_failed`.
    public static func archive(_ authData: String, dedupKeys: [String]) -> BridgeRequest {
        var request = BridgeRequest(command: "archive", authData: authData)
        request.dedupKeys = dedupKeys
        return request
    }

    public static func verifyOriginal(_ authData: String, items: [OriginalVerificationItem]) -> BridgeRequest {
        var request = BridgeRequest(command: "verify-original", authData: authData)
        request.verificationItems = items
        return request
    }

    /// Reads one account completely into `out` (a snapshot file).
    public static func snapshot(_ authData: String, out: URL, timeout: Int = 60) -> BridgeRequest {
        var request = BridgeRequest(command: "snapshot", authData: authData, timeout: timeout)
        request.out = out.path
        return request
    }

    /// No credential and no network: two snapshot files and a ledger in, a plan out.
    public static func replicatePlan(source: URL, target: URL, ledger: URL, out: URL, scopes: ReplicateScopes) -> BridgeRequest {
        var request = BridgeRequest(command: "replicate-plan")
        request.source = source.path
        request.target = target.path
        request.ledger = ledger.path
        request.out = out.path
        request.scopes = scopes
        return request
    }

    /// `authData` is the target's credential, `sourceAuthData` the reference's.
    public static func replicateApply(_ authData: String, sourceAuthData: String, plan: URL, source: URL, target: URL, ledger: URL,
                                      workDir: URL, threads: Int, confirmRemovals: Bool, allowTitleFills: Bool = false,
                                      maxTempBytes: Int64 = 2_147_483_648, timeout: Int = 60) -> BridgeRequest {
        var request = BridgeRequest(command: "replicate-apply", authData: authData, threads: threads, timeout: timeout)
        request.sourceAuthData = sourceAuthData
        request.plan = plan.path
        request.source = source.path
        request.target = target.path
        request.ledger = ledger.path
        request.workDir = workDir.path
        request.confirmRemovals = confirmRemovals
        request.allowTitleFills = allowTitleFills
        request.maxTempBytes = maxTempBytes
        return request
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(command, forKey: .command)
        try values.encodeIfPresent(authData, forKey: .authData)
        if let verificationItems {
            try values.encode(verificationItems, forKey: .items)
        } else {
            try values.encodeIfPresent(items, forKey: .items)
        }
        try values.encodeIfPresent(quality, forKey: .quality)
        try values.encodeIfPresent(threads, forKey: .threads)
        try values.encodeIfPresent(force, forKey: .force)
        try values.encodeIfPresent(timeout, forKey: .timeout)
        try values.encodeIfPresent(album, forKey: .album)
        try values.encodeIfPresent(mediaKeys, forKey: .mediaKeys)
        try values.encodeIfPresent(dedupKeys, forKey: .dedupKeys)
        try values.encodeIfPresent(sourceAuthData, forKey: .sourceAuthData)
        try values.encodeIfPresent(out, forKey: .out)
        try values.encodeIfPresent(source, forKey: .source)
        try values.encodeIfPresent(target, forKey: .target)
        try values.encodeIfPresent(ledger, forKey: .ledger)
        try values.encodeIfPresent(plan, forKey: .plan)
        try values.encodeIfPresent(workDir, forKey: .workDir)
        try values.encodeIfPresent(scopes, forKey: .scopes)
        try values.encodeIfPresent(confirmRemovals, forKey: .confirmRemovals)
        try values.encodeIfPresent(allowTitleFills, forKey: .allowTitleFills)
        try values.encodeIfPresent(maxTempBytes, forKey: .maxTempBytes)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

/// gpmc's per-file phases, plus `unknown` so a newer gpmc cannot break decoding.
public enum UploadPhase: String, Sendable {
    case hashing, checking, uploading, finalizing, complete, skipped, error, unknown
}

public enum FatalKind: String, Sendable {
    case auth, network, request, `internal`, unknown
    /// Google answered 429: every upload waits, then the run carries on.
    case rateLimit = "rate_limit"
    /// The Google account has no room left; nothing more can be stored.
    case storageFull = "storage_full"
}

public enum BridgeEvent: Equatable, Sendable {
    case version(protocolVersion: Int, gpmc: String?, python: String?)
    case auth(email: String?)
    case progress(id: String?, phase: UploadPhase, completed: Int64, total: Int64)
    case item(id: String, mediaKey: String, existing: Bool)
    /// A new, independently downloaded Google original matched the still
    /// staged local bytes. It does not itself authorize source deletion.
    case verified(id: String, mediaKey: String, sha256: String, bytes: Int64)
    /// `retryable` is the bridge's own reading of the failure; nil from a
    /// bridge that predates the field.
    case itemFailed(id: String, message: String, retryable: Bool?)
    /// `mediaKeys`: the keys actually added, from a split-missing album
    /// call; nil means every key sent went in.
    case album(id: String, added: Int, mediaKeys: [String]?)
    case albumFailed(message: String)
    /// Media keys an album call found Google no longer has; sent before the
    /// album event, and those keys are not among its `added`.
    case missingMedia(mediaKeys: [String])
    /// One archive call's keys, once Google accepted them.
    case archived(dedupKeys: [String])
    /// Google refused one archive call's keys; the request goes on.
    case archiveFailed(dedupKeys: [String], message: String)
    case done(uploaded: Int, existing: Int, failed: Int)
    /// The bridge honoured a SIGTERM; files not yet reported were abandoned.
    case stopped
    case fatal(kind: FatalKind, message: String)
    /// A serve session finished answering one request; `code` is the exit
    /// status a one-shot bridge would have had for it.
    case served(code: Int32)
    // Replicate (docs/REPLICATE.md), protocol 1 additions.
    case snapshotProgress(pages: Int, items: Int)
    case snapshot(SnapshotReport)
    case plan(summary: ReplicatePlanSummary, skipped: ReplicatePlanSkipped, alarm: Bool, path: String, held: ReplicatePlanHeld)
    case replicateProgress(phase: ReplicatePhase, done: Int64, total: Int64, bytesDown: Int64, bytesUp: Int64)
    case replicateItem(dedup: String, mediaKey: String, existing: Bool)
    case replicateItemFailed(dedup: String, name: String?, message: String, retryable: Bool?)
    case replicateAlbum(source: String, target: String, title: String?, created: Bool, added: Int, adopted: Bool = false, matched: ReplicateAlbumMatch? = nil, held: ReplicateAlbumHold? = nil)
    /// An album that could not be filled while the run went on (anything but
    /// a rate limit, the network or a refused sign-in, which end the request).
    /// The title is the owner's own text: the page may show it, the timeline never.
    case replicateAlbumFailed(source: String, title: String?, message: String, retryable: Bool?)
    /// An archive or favourite change Google refused; the run goes on, and the
    /// page counts them. The name is the owner's own text: never in the timeline.
    /// `count` is how many flag changes the line stands for: a whole refused batch is one
    /// line with no dedup and a count above 1.
    case replicateFlagFailed(dedup: String?, name: String?, count: Int, message: String, retryable: Bool?)
    case replicateDone(ReplicateTotals)
    case unknown(type: String)

    public struct DecodingError: Error, Equatable {
        public let line: String
    }

    public static func decode(_ line: Data) throws -> BridgeEvent {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = object["type"] as? String
        else { throw DecodingError(line: String(decoding: line, as: UTF8.self)) }

        func string(_ key: String) -> String? { object[key] as? String }
        func int(_ key: String) -> Int { (object[key] as? NSNumber)?.intValue ?? 0 }
        func int64(_ key: String) -> Int64 { (object[key] as? NSNumber)?.int64Value ?? 0 }

        switch type {
        case "version":
            return .version(protocolVersion: int("protocol"), gpmc: string("gpmc"), python: string("python"))
        case "auth":
            return .auth(email: string("email"))
        case "progress":
            return .progress(id: string("id"), phase: UploadPhase(rawValue: string("phase") ?? "") ?? .unknown,
                             completed: int64("bytes_completed"), total: int64("bytes_total"))
        case "item":
            guard let id = string("id"), let key = string("media_key") else { break }
            return .item(id: id, mediaKey: key, existing: string("status") == "existing")
        case "verified":
            guard let id = string("id"), let key = string("media_key"), let sha256 = string("sha256") else { break }
            return .verified(id: id, mediaKey: key, sha256: sha256, bytes: int64("bytes"))
        case "item_failed":
            guard let id = string("id") else { break }
            return .itemFailed(id: id, message: string("message") ?? "upload failed", retryable: object["retryable"] as? Bool)
        case "album":
            guard let id = string("album_id") else { break }
            return .album(id: id, added: int("added"), mediaKeys: object["media_keys"] as? [String])
        case "album_failed":
            return .albumFailed(message: string("message") ?? "adding to album failed")
        case "missing_media":
            guard let keys = object["media_keys"] as? [String] else { break }
            return .missingMedia(mediaKeys: keys)
        case "archived":
            guard let keys = object["dedup_keys"] as? [String] else { break }
            return .archived(dedupKeys: keys)
        case "archive_failed":
            guard let keys = object["dedup_keys"] as? [String] else { break }
            return .archiveFailed(dedupKeys: keys, message: string("message") ?? "archiving failed")
        case "done":
            return .done(uploaded: int("uploaded"), existing: int("existing"), failed: int("failed"))
        case "stopped":
            return .stopped
        case "fatal":
            return .fatal(kind: FatalKind(rawValue: string("kind") ?? "") ?? .unknown, message: string("message") ?? "")
        case "served":
            guard let code = object["code"] as? NSNumber else { break }
            return .served(code: code.int32Value)
        case "snapshot_progress":
            return .snapshotProgress(pages: int("pages"), items: int("items"))
        case "snapshot":
            return .snapshot(SnapshotReport(object))
        case "plan":
            guard let path = string("path") else { break }
            return .plan(summary: ReplicatePlanSummary(object["summary"] as? [String: Any] ?? [:]),
                         skipped: ReplicatePlanSkipped(object["skipped"] as? [String: Any] ?? [:]),
                         alarm: object["alarm"] as? Bool ?? false, path: path,
                         held: ReplicatePlanHeld(object["held"] as? [String: Any] ?? [:]))
        case "replicate_progress":
            return .replicateProgress(phase: ReplicatePhase(rawValue: string("phase") ?? "") ?? .unknown, done: int64("done"),
                                      total: int64("total"), bytesDown: int64("bytes_down"), bytesUp: int64("bytes_up"))
        case "replicate_item":
            guard let dedup = string("dedup"), let key = string("media_key") else { break }
            return .replicateItem(dedup: dedup, mediaKey: key, existing: string("status") == "existing")
        case "replicate_item_failed":
            guard let dedup = string("dedup") else { break }
            return .replicateItemFailed(dedup: dedup, name: string("name"), message: string("message") ?? "copy failed",
                                        retryable: object["retryable"] as? Bool)
        case "replicate_album":
            guard let source = string("source") else { break }
            return .replicateAlbum(source: source, target: string("target") ?? "", title: string("title"),
                                   created: object["created"] as? Bool ?? false, added: int("added"), adopted: object["adopted"] as? Bool ?? false,
                                   matched: string("matched").map(ReplicateAlbumMatch.init(wire:)),
                                   held: string("held").map(ReplicateAlbumHold.init(wire:)))
        case "replicate_album_failed":
            guard let source = string("source") else { break }
            return .replicateAlbumFailed(source: source, title: string("title"), message: string("message") ?? "adding to the album failed",
                                         retryable: object["retryable"] as? Bool)
        case "replicate_flag_failed":
            return .replicateFlagFailed(dedup: string("dedup"), name: string("name"),
                                        count: max(1, (object["count"] as? Int) ?? 1), message: string("message") ?? "changing the flag failed",
                                        retryable: object["retryable"] as? Bool)
        case "replicate_done":
            return .replicateDone(ReplicateTotals(object))
        default:
            return .unknown(type: type)
        }
        throw DecodingError(line: String(decoding: line, as: UTF8.self))
    }
}

/// Splits a byte stream into newline-terminated lines; a partial trailing
/// line waits for the next chunk (pipes deliver whatever size they like).
public struct LineSplitter: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ chunk: Data) -> [Data] {
        buffer.append(chunk)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let line = buffer[buffer.startIndex..<newline]
            if !line.isEmpty { lines.append(Data(line)) }
            buffer = Data(buffer[buffer.index(after: newline)...])
        }
        return lines
    }

    /// Whatever is left once the stream has closed.
    public mutating func finish() -> Data? {
        defer { buffer = Data() }
        return buffer.isEmpty ? nil : buffer
    }
}
