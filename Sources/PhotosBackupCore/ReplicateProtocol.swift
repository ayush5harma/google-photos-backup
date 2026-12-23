import Foundation

// The Swift half of the Replicate commands in docs/REPLICATE.md: what a
// request carries and what the bridge answers, decoded tolerantly (a missing
// or newer field never fails a line, as for the older events).

/// Which parts of an account Replicate brings in line. All of them by
/// default; a removal is still only a plan until the owner confirms it.
public struct ReplicateScopes: Codable, Equatable, Sendable {
    public var photos: Bool
    public var albums: Bool
    public var archive: Bool
    public var favourites: Bool
    public var removals: Bool

    public init(photos: Bool = true, albums: Bool = true, archive: Bool = true, favourites: Bool = true, removals: Bool = true) {
        self.photos = photos
        self.albums = albums
        self.archive = archive
        self.favourites = favourites
        self.removals = removals
    }
}

/// `replicate_progress.phase`, plus `unknown` so a newer bridge cannot break decoding.
public enum ReplicatePhase: String, Sendable {
    case copy, albums, archive, favourite, removals, unknown
}

private extension KeyedDecodingContainer {
    func count(_ key: Key) -> Int { (try? decodeIfPresent(Int.self, forKey: key)) ?? 0 }
    func bytes(_ key: Key) -> Int64 { (try? decodeIfPresent(Int64.self, forKey: key)) ?? 0 }
    func flag(_ key: Key) -> Bool { (try? decodeIfPresent(Bool.self, forKey: key)) ?? false }
    func text(_ key: Key) -> String { (try? decodeIfPresent(String.self, forKey: key)) ?? "" }
}

/// Builds a model from the JSON object of an event, through its Codable form.
private func model<T: Decodable>(_ object: [String: Any], as type: T.Type) -> T? {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
}

/// The `snapshot` event: what one complete read of an account found.
public struct SnapshotReport: Codable, Equatable, Sendable {
    public var items = 0
    public var albums = 0
    public var entries = 0
    public var archived = 0
    public var favourites = 0
    public var trashed = 0
    public var untitled = 0
    public var unhashed = 0
    /// Locked Folder items: never readable by the bridge, never copied.
    public var locked = 0
    /// Rows the bridge could not read; any above zero makes `complete` false.
    public var undecoded = 0
    /// Rows Google sent that could not be read: treated like locked ones,
    /// left alone on both sides.
    public var unreadable = 0
    /// Albums that hold other people's photos: they are shared, and are
    /// replicated as private albums, never filled by title on a target.
    public var sharedAlbums = 0
    /// False when the read ended early: a plan against it raises the alarm.
    public var complete = false
    public var quotaBytes: Int64 = 0

    public init() {}

    init(_ object: [String: Any]) {
        self = model(object, as: Self.self) ?? Self()
    }

    private enum CodingKeys: String, CodingKey {
        case items, albums, entries, archived, favourites, trashed, untitled, unhashed, locked, undecoded, complete
        case quotaBytes = "quota_bytes"
        case sharedAlbums = "shared_albums"
        case unreadable
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = c.count(.items)
        albums = c.count(.albums)
        entries = c.count(.entries)
        archived = c.count(.archived)
        favourites = c.count(.favourites)
        trashed = c.count(.trashed)
        untitled = c.count(.untitled)
        unhashed = c.count(.unhashed)
        locked = c.count(.locked)
        undecoded = c.count(.undecoded)
        sharedAlbums = c.count(.sharedAlbums)
        unreadable = c.count(.unreadable)
        complete = c.flag(.complete)
        quotaBytes = c.bytes(.quotaBytes)
    }
}

/// `summary` of the plan event and of the plan file.
public struct ReplicatePlanSummary: Codable, Equatable, Sendable {
    public var copy = 0
    public var copyBytes: Int64 = 0
    public var albumsCreate = 0
    public var albumsFill = 0
    public var albumAdds = 0
    public var archive = 0
    public var favourite = 0
    public var trash = 0
    public var albumRemovals = 0
    /// Of `albumsFill`, albums matched to an existing target album by title
    /// alone: nothing is added to them without the owner's confirmation.
    public var titleFills = 0
    public var titleFillAdds = 0
    /// Target albums left alone because they hold other people's photos.
    public var albumsHeldShared = 0
    /// Reference albums not created because an album without a title on the
    /// target already holds some of the same photos and may be the same album.
    /// Like the shared ones they are work deliberately not done, so they are
    /// not part of `isEmpty`. Absent from a bridge that predates the per-album hold.
    public var albumsHeldUntitled = 0

    public init() {}

    init(_ object: [String: Any]) {
        self = model(object, as: Self.self) ?? Self()
    }

    /// Nothing for Replicate to do for this account.
    public var isEmpty: Bool {
        copy == 0 && albumsCreate == 0 && albumsFill == 0 && albumAdds == 0 && archive == 0 && favourite == 0
            && trash == 0 && albumRemovals == 0
    }

    private enum CodingKeys: String, CodingKey {
        case copy, archive, favourite, trash
        case copyBytes = "copy_bytes"
        case albumsCreate = "albums_create"
        case albumsFill = "albums_fill"
        case albumAdds = "album_adds"
        case albumRemovals = "album_removals"
        case titleFills = "title_fills"
        case titleFillAdds = "title_fill_adds"
        case albumsHeldShared = "albums_held_shared"
        case albumsHeldUntitled = "albums_held_untitled"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        titleFills = c.count(.titleFills)
        titleFillAdds = c.count(.titleFillAdds)
        albumsHeldShared = c.count(.albumsHeldShared)
        albumsHeldUntitled = c.count(.albumsHeldUntitled)
        copy = c.count(.copy)
        copyBytes = c.bytes(.copyBytes)
        albumsCreate = c.count(.albumsCreate)
        albumsFill = c.count(.albumsFill)
        albumAdds = c.count(.albumAdds)
        archive = c.count(.archive)
        favourite = c.count(.favourite)
        trash = c.count(.trash)
        albumRemovals = c.count(.albumRemovals)
    }
}

/// What the plan left out on purpose.
public struct ReplicatePlanSkipped: Codable, Equatable, Sendable {
    /// In the target's trash: never restored.
    public var targetTrashed = 0
    public var untitledAlbums = 0
    public var unhashed = 0
    /// Locked Folder items of the reference, left alone.
    public var locked = 0
    /// Rows Google sent that could not be read: treated like locked ones, left alone.
    public var unreadable = 0

    public init() {}

    init(_ object: [String: Any]) {
        self = model(object, as: Self.self) ?? Self()
    }

    private enum CodingKeys: String, CodingKey {
        case targetTrashed = "target_trashed"
        case untitledAlbums = "untitled_albums"
        case unhashed, locked, unreadable
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        targetTrashed = c.count(.targetTrashed)
        untitledAlbums = c.count(.untitledAlbums)
        unhashed = c.count(.unhashed)
        locked = c.count(.locked)
        unreadable = c.count(.unreadable)
    }
}

/// What the planner held back on purpose, and why (`held` of the plan event).
/// A reason this app does not know is kept as `.other`, so the page still says
/// that the step was held.
public struct ReplicatePlanHeld: Decodable, Equatable, Sendable {
    public enum Removals: Equatable, Sendable {
        /// The reference could not be read completely: no removal is proposed.
        case sourceIncomplete
        case other
    }

    public enum AlbumCreate: Equatable, Sendable {
        /// Some of the target's own albums could not be read.
        case targetIncomplete
        /// The target has albums without a title, so an existing one of the same name cannot be ruled out.
        /// Only a bridge that predates the per-album hold sends this; a newer one holds the one album instead.
        case targetUntitled
        case other
    }

    public var removals: Removals?
    public var albumCreate: AlbumCreate?

    public init(removals: Removals? = nil, albumCreate: AlbumCreate? = nil) {
        self.removals = removals
        self.albumCreate = albumCreate
    }

    init(_ object: [String: Any]) {
        self = model(object, as: Self.self) ?? Self()
    }

    private enum CodingKeys: String, CodingKey {
        case removals
        case albumCreate = "album_create"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let removal = try? c.decodeIfPresent(String.self, forKey: .removals)
        removals = removal.map { $0 == "source_incomplete" ? .sourceIncomplete : .other }
        let create = try? c.decodeIfPresent(String.self, forKey: .albumCreate)
        albumCreate = create.map {
            switch $0 {
            case "target_incomplete": .targetIncomplete
            case "target_untitled": .targetUntitled
            default: .other
            }
        }
    }

    public var isEmpty: Bool { removals == nil && albumCreate == nil }
}

/// The `replicate_done` event.
public struct ReplicateTotals: Codable, Equatable, Sendable {
    public var copied = 0
    public var existing = 0
    public var failed = 0
    public var albumsCreated = 0
    public var albumsFilled = 0
    /// Albums the bridge reported as failed and went on without; 0 from a
    /// bridge that predates the counter.
    public var albumsFailed = 0
    /// Albums Google made although it answered an error: the run keeps them
    /// rather than creating a second one.
    public var albumsAdopted = 0
    public var albumAdds = 0
    public var archived = 0
    public var unarchived = 0
    public var favourited = 0
    public var unfavourited = 0
    public var trashed = 0
    /// Removals the plan held that the request did not confirm.
    public var removalsUnconfirmed = 0
    public var albumRemovalsUnsupported = 0
    /// Trash candidates the reference turned out to still hold: not trashed,
    /// they stay pending.
    public var removalsStillInReference = 0
    /// Trash candidates the bridge could not ask the reference about; they stay pending.
    public var removalsUnchecked = 0
    /// Albums matched to an existing target album by title that were not
    /// filled, because the owner did not confirm them for this run.
    public var titleFillsUnconfirmed = 0
    /// Archive or favourite changes Google refused; the run went on.
    public var flagsFailed = 0

    public init() {}

    init(_ object: [String: Any]) {
        self = model(object, as: Self.self) ?? Self()
    }

    /// Adds every counter of another try of the same target.
    public mutating func add(_ other: ReplicateTotals) {
        copied += other.copied
        existing += other.existing
        failed += other.failed
        albumsCreated += other.albumsCreated
        albumsFilled += other.albumsFilled
        albumsFailed += other.albumsFailed
        albumsAdopted += other.albumsAdopted
        albumAdds += other.albumAdds
        archived += other.archived
        unarchived += other.unarchived
        favourited += other.favourited
        unfavourited += other.unfavourited
        trashed += other.trashed
        removalsUnconfirmed += other.removalsUnconfirmed
        albumRemovalsUnsupported += other.albumRemovalsUnsupported
        removalsStillInReference += other.removalsStillInReference
        removalsUnchecked += other.removalsUnchecked
        titleFillsUnconfirmed += other.titleFillsUnconfirmed
        flagsFailed += other.flagsFailed
    }

    private enum CodingKeys: String, CodingKey {
        case copied, existing, failed, archived, unarchived, favourited, unfavourited, trashed
        case albumsCreated = "albums_created"
        case albumsFilled = "albums_filled"
        case albumsFailed = "albums_failed"
        case albumsAdopted = "albums_adopted"
        case removalsStillInReference = "removals_still_in_reference"
        case removalsUnchecked = "removals_unchecked"
        case titleFillsUnconfirmed = "title_fills_unconfirmed"
        case flagsFailed = "flags_failed"
        case albumAdds = "album_adds"
        case removalsUnconfirmed = "removals_unconfirmed"
        case albumRemovalsUnsupported = "album_removals_unsupported"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        copied = c.count(.copied)
        existing = c.count(.existing)
        failed = c.count(.failed)
        albumsCreated = c.count(.albumsCreated)
        albumsFilled = c.count(.albumsFilled)
        albumsFailed = c.count(.albumsFailed)
        albumsAdopted = c.count(.albumsAdopted)
        removalsStillInReference = c.count(.removalsStillInReference)
        removalsUnchecked = c.count(.removalsUnchecked)
        titleFillsUnconfirmed = c.count(.titleFillsUnconfirmed)
        flagsFailed = c.count(.flagsFailed)
        albumAdds = c.count(.albumAdds)
        archived = c.count(.archived)
        unarchived = c.count(.unarchived)
        favourited = c.count(.favourited)
        unfavourited = c.count(.unfavourited)
        trashed = c.count(.trashed)
        removalsUnconfirmed = c.count(.removalsUnconfirmed)
        albumRemovalsUnsupported = c.count(.albumRemovalsUnsupported)
    }
}

/// The parts of a plan file the app reads: the totals, what was skipped and
/// the removals by name. The copy list and album fills stay in the file for
/// the bridge; decoding ignores them, so a plan of tens of thousands of
/// items costs the app nothing.
public struct ReplicatePlanFile: Codable, Equatable, Sendable {
    public var summary = ReplicatePlanSummary()
    public var skipped = ReplicatePlanSkipped()
    public var removals = ReplicateRemovals()
    /// The albums the plan creates or fills, by title, so the owner can read
    /// them before running; entries that add nothing are left out, except an
    /// album held back, which the page lists as left alone.
    public var albums: [ReplicatePlanAlbum] = []
    /// The file has an album list that could not be decoded, which leaves
    /// `albums` empty: not the same as a plan with no albums.
    public var albumsUnreadable = false

    public init() {}

    public init(summary: ReplicatePlanSummary, skipped: ReplicatePlanSkipped, removals: ReplicateRemovals, albums: [ReplicatePlanAlbum] = []) {
        self.summary = summary
        self.skipped = skipped
        self.removals = removals
        self.albums = albums
    }

    private enum CodingKeys: String, CodingKey { case summary, skipped, removals, albums }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = (try? c.decodeIfPresent(ReplicatePlanSummary.self, forKey: .summary)) ?? ReplicatePlanSummary()
        skipped = (try? c.decodeIfPresent(ReplicatePlanSkipped.self, forKey: .skipped)) ?? ReplicatePlanSkipped()
        removals = (try? c.decodeIfPresent(ReplicateRemovals.self, forKey: .removals)) ?? ReplicateRemovals()
        if c.contains(.albums) {
            if let list = try? c.decode([ReplicatePlanAlbum].self, forKey: .albums) {
                albums = list.filter { $0.adds > 0 || $0.held != nil }
            } else {
                albumsUnreadable = true
            }
        }
    }

    public static func read(_ url: URL) throws -> ReplicatePlanFile {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

/// Why the bridge did not fill an album in `replicate_album`.
public enum ReplicateAlbumHold: Equatable, Sendable {
    /// The target album holds other people's photos.
    case targetShared
    /// Matched by title and not confirmed for this run: `added` is 0.
    case titleUnconfirmed
    /// Not created: an album without a title on the target already holds some of its photos.
    case targetUntitled
    case other

    init(wire: String) {
        switch wire {
        case "target_shared": self = .targetShared
        case "target_untitled": self = .targetUntitled
        case "title_unconfirmed": self = .titleUnconfirmed
        default: self = .other
        }
    }
}

/// How an album of the plan found its place on the target.
public enum ReplicateAlbumMatch: String, Equatable, Sendable {
    /// Paired with the target album by an earlier Replicate.
    case ledger
    /// Matched to an existing target album by its title alone.
    case title
    /// A new album, made for the run.
    case new

    /// An unknown value reads as `.title`, the kind that asks the owner first.
    init(wire: String) { self = Self(rawValue: wire) ?? .title }
}

/// One album entry of the plan: an album the target does not have yet
/// (`creates`), or one it has that gets `adds` items. A target album paired
/// only by title is filled only on the owner's confirmation, and one that
/// holds other people's photos is never filled (`held`).
public struct ReplicatePlanAlbum: Codable, Equatable, Sendable {
    public enum Held: Equatable, Sendable {
        /// The target album holds other people's photos, so it is shared.
        case targetShared
        /// Not created: an album without a title on the target already holds
        /// some of the same photos, so it could be the same album.
        case targetUntitled
        /// A reason this app does not know. Still held: never read as "not held".
        case other

        init(wire: String) {
            switch wire {
            case "target_shared": self = .targetShared
            case "target_untitled": self = .targetUntitled
            default: self = .other
            }
        }

        var wire: String {
            switch self {
            case .targetShared: "target_shared"
            case .targetUntitled: "target_untitled"
            case .other: "other"
            }
        }
    }

    public var title: String
    public var creates: Bool
    public var adds: Int
    /// The target album's id; nil for an album to create. Confirmations
    /// compare these, never titles: two albums may share one.
    public var target: String?
    public var matched: ReplicateAlbumMatch
    public var held: Held?
    /// What a held album would have received.
    public var wouldAdd: Int

    public init(title: String, creates: Bool, adds: Int, target: String? = nil, matched: ReplicateAlbumMatch? = nil, held: Held? = nil, wouldAdd: Int = 0) {
        self.title = title
        self.creates = creates
        self.adds = adds
        self.target = target
        self.matched = matched ?? (creates ? .new : .title)
        self.held = held
        self.wouldAdd = wouldAdd
    }

    /// The item keys of `add` are counted and dropped: a plan can add tens of
    /// thousands of them.
    private struct Skipped: Decodable { init(from decoder: Decoder) throws {} }

    private enum CodingKeys: String, CodingKey {
        case title, target, add, matched, held
        case wouldAdd = "would_add"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = c.text(.title)
        target = (try? c.decodeIfPresent(String.self, forKey: .target)) ?? nil
        adds = ((try? c.decodeIfPresent([Skipped].self, forKey: .add)) ?? nil)?.count ?? 0
        wouldAdd = c.count(.wouldAdd)
        let reason = (try? c.decodeIfPresent(String.self, forKey: .held)) ?? nil
        held = reason.map(Held.init(wire:))
        let wire = (try? c.decodeIfPresent(String.self, forKey: .matched)) ?? nil
        creates = wire.map { ReplicateAlbumMatch(wire: $0) == .new } ?? (target == nil)
        // The bridge treats an entry that does not say how it was found as matched
        // by title; so does the page, which then asks the owner.
        matched = wire.map(ReplicateAlbumMatch.init(wire:)) ?? (creates ? .new : .title)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(title, forKey: .title)
        try c.encode(creates ? nil : (target ?? "existing") as String?, forKey: .target)
        try c.encode(matched.rawValue, forKey: .matched)
        try c.encode(held?.wire, forKey: .held)
        try c.encode(Array(repeating: "", count: adds), forKey: .add)
        if wouldAdd > 0 { try c.encode(wouldAdd, forKey: .wouldAdd) }
    }
}

public struct ReplicateRemovals: Codable, Equatable, Sendable {
    /// Moved to the target's trash, and only when the owner confirms.
    public var trash: [TrashEntry] = []
    /// Out of an album: gpmc 0.9.0 cannot, so these are for the owner to do by hand.
    public var album: [AlbumEntry] = []
    /// Albums the reference no longer has; nothing is done about them.
    public var albumsDeleted: [String] = []
    /// The read of the reference looks incomplete, or the removals are a large
    /// share of the library: the owner is told before anything is confirmed.
    public var alarm = false

    public init() {}

    public init(trash: [TrashEntry] = [], album: [AlbumEntry] = [], albumsDeleted: [String] = [], alarm: Bool = false) {
        self.trash = trash
        self.album = album
        self.albumsDeleted = albumsDeleted
        self.alarm = alarm
    }

    public struct TrashEntry: Codable, Equatable, Sendable {
        public var dedup: String
        public var name: String

        public init(dedup: String, name: String) {
            self.dedup = dedup
            self.name = name
        }
    }

    public struct AlbumEntry: Codable, Equatable, Sendable {
        public var source: String
        public var target: String
        public var title: String
        public var dedup: String
        public var name: String

        public init(source: String, target: String, title: String, dedup: String, name: String) {
            self.source = source
            self.target = target
            self.title = title
            self.dedup = dedup
            self.name = name
        }
    }

    private enum CodingKeys: String, CodingKey {
        case trash, album, alarm
        case albumsDeleted = "albums_deleted"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trash = (try? c.decodeIfPresent([TrashEntry].self, forKey: .trash)) ?? []
        album = (try? c.decodeIfPresent([AlbumEntry].self, forKey: .album)) ?? []
        albumsDeleted = (try? c.decodeIfPresent([String].self, forKey: .albumsDeleted)) ?? []
        alarm = c.flag(.alarm)
    }
}

/// What a snapshot file says about charged storage: `q` of each item and
/// whether the read was whole, read after a run to report what the copied
/// items cost the target.
public struct ReplicateSnapshotFile: Decodable, Sendable {
    public struct Item: Decodable, Sendable {
        public var q: Int64?
        /// 1 on a row the bridge could not read; it files such a row with `q` 0.
        public var u: Int?
    }

    public var items: [String: Item]
    /// Absent reads as not complete.
    public var complete: Bool?

    public static func read(_ url: URL) throws -> ReplicateSnapshotFile {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    /// Storage the target charges for `copied` (dedup keys), among the items it holds now.
    public func charged(for copied: Set<String>) -> ReplicateCharge {
        var charge = ReplicateCharge()
        charge.copies = copied.count
        charge.complete = complete ?? false
        for key in copied {
            guard let item = items[key] else { continue }
            charge.found += 1
            guard item.u != 1, let q = item.q, q >= 0 else {
                charge.unreadable += 1
                continue
            }
            if q > 0 {
                charge.items += 1
                charge.bytes += q
            }
        }
        return charge
    }
}

/// The storage the target charges for what Replicate copied: Rule 1 says none.
public struct ReplicateCharge: Equatable, Sendable {
    /// Items the run copied, whose charge is being asked for.
    public var copies = 0
    /// Copied items found in the fresh read of the target.
    public var found = 0
    /// Of those, items whose charge could not be read.
    public var unreadable = 0
    /// Of those found, items with charged bytes.
    public var items = 0
    public var bytes: Int64 = 0
    /// The read the charge comes from was whole.
    public var complete = false

    public init() {}

    public var notFound: Int { max(0, copies - found) }

    /// The one case in which the page may say the copies cost nothing: the
    /// run reported every copy it made, each was found again by a whole read,
    /// and each one's charge was read as nothing. A sum of 0 bytes alone says
    /// that about an empty read too (2026-12-23 review of the ports).
    public func confirmsNothingCharged(everyCopyReported: Bool) -> Bool {
        everyCopyReported && complete && notFound == 0 && unreadable == 0 && items == 0 && bytes == 0
    }
}
