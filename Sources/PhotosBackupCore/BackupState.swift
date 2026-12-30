import Foundation

/// Which version of a Photos asset a backup holds, so an edit made later
/// can be told apart from the version Google has.
public struct EditStamp: Codable, Equatable, Sendable {
    /// PHAsset.modificationDate when the uploaded rendition was exported.
    public var modified: Date
    /// Whether that rendition was the edited one; nil when not known (an
    /// upload from before stamps were kept).
    public var edited: Bool?
    /// For an edited rendition: a SHA-256 of the asset's adjustment data,
    /// which changes only when the edit does (not on a favourite, a keyword
    /// or a re-render). nil when unedited, unknown, or Photos had none.
    public var editIdentity: String?

    public init(modified: Date, edited: Bool?, editIdentity: String? = nil) {
        self.modified = modified
        self.edited = edited
        self.editIdentity = editIdentity
    }
}

/// One Photos asset that Google Photos has confirmed, by its media key.
public struct BackupRecord: Codable, Equatable, Sendable {
    public var mediaKey: String
    public var date: Date
    /// Google already had these bytes (gpmc's hash check), so nothing was sent.
    public var existing: Bool
    /// Photos assets only; Messages items never change.
    public var editStamp: EditStamp?
    /// SHA-1 of the bytes sent: nil for records from before it was kept.
    public var sha1: Data?
    /// WhatsApp items only: its file was gone before its SHA-1 was read, so
    /// there is nothing to archive it by.
    public var unarchivable: Bool?
    /// WhatsApp items only: when Google refused to archive this item alone.
    public var archiveRefused: Date?
    /// WhatsApp items only: Google confirmed it left the main view.
    public var archived: Bool?

    public init(mediaKey: String, date: Date, existing: Bool, editStamp: EditStamp? = nil) {
        self.mediaKey = mediaKey
        self.date = date
        self.existing = existing
        self.editStamp = editStamp
    }
}

/// The Google Photos album standing in for one Photos album.
///
/// The app adds to a Google album but never removes from it, and cannot
/// read what it holds: a photo the owner took out of a (perhaps shared)
/// album by hand is invisible to it. So once an album is linked, only
/// photos that joined the Photos album since are ever sent to it; the
/// members recorded here are never sent again.
public struct AlbumMirror: Codable, Equatable, Sendable {
    /// Unset until the first batch creates the album.
    public var googleAlbumID: String?
    /// Assets already added to that album, never sent to it again.
    public var addedAssetIDs: Set<String>
    /// Members taken as known without being sent: the whole album when its
    /// record of members was found empty (rebaselineUnknownMirrors), and
    /// held members the owner chose to skip. Never sent to the album, and
    /// kept apart from added ones. nil when there are none, so a record that never
    /// needed it is written exactly as before.
    public var knownAssetIDs: Set<String>?
    /// Members cleared to go into the linked album whatever their number:
    /// the ones the album was created with, until they are in (a first run
    /// that stops part-way is not a re-add), and held members the owner
    /// chose to add. Dropped as they go in; nil when there are none.
    public var approvedAssetIDs: Set<String>?
    /// Members a run held back (past BackupPlanner.linkedAlbumAddLimit),
    /// kept until the owner chooses Add Them or Skip, so a hold whose cause
    /// is gone by the next run (earlier adds in that run) never turns into
    /// an add by itself. nil when there are none.
    public var heldAssetIDs: Set<String>?

    public init(googleAlbumID: String? = nil, addedAssetIDs: Set<String> = [], knownAssetIDs: Set<String>? = nil,
                approvedAssetIDs: Set<String>? = nil, heldAssetIDs: Set<String>? = nil) {
        self.googleAlbumID = googleAlbumID
        self.addedAssetIDs = addedAssetIDs
        self.knownAssetIDs = knownAssetIDs
        self.approvedAssetIDs = approvedAssetIDs
        self.heldAssetIDs = heldAssetIDs
    }

    private enum CodingKeys: String, CodingKey {
        case googleAlbumID, addedAssetIDs, knownAssetIDs, approvedAssetIDs, heldAssetIDs
    }

    /// A mirror whose member list is missing (a hand edit, a damaged file)
    /// still loads, as a linked album with no record of its members, which
    /// the next run re-baselines instead of refilling; the rest of the
    /// record loads with it rather than the whole file being refused.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        googleAlbumID = try container.decodeIfPresent(String.self, forKey: .googleAlbumID)
        addedAssetIDs = try container.decodeIfPresent(Set<String>.self, forKey: .addedAssetIDs) ?? []
        knownAssetIDs = try container.decodeIfPresent(Set<String>.self, forKey: .knownAssetIDs)
        approvedAssetIDs = try container.decodeIfPresent(Set<String>.self, forKey: .approvedAssetIDs)
        heldAssetIDs = try container.decodeIfPresent(Set<String>.self, forKey: .heldAssetIDs)
    }

    /// Removes members from one of the optional sets, keeping nil for none.
    mutating func drop(_ ids: Set<String>, from set: WritableKeyPath<AlbumMirror, Set<String>?>) {
        guard let current = self[keyPath: set] else { return }
        let rest = current.subtracting(ids)
        self[keyPath: set] = rest.isEmpty ? nil : rest
    }

    /// Whether the mirror knows what its album held when linked: some member
    /// added, or a known list, even an empty one (an album re-baselined
    /// while empty). Without one, a linked album takes nothing until it is
    /// re-baselined.
    public var hasRecord: Bool { !addedAssetIDs.isEmpty || knownAssetIDs != nil }

    /// Every member this mirror has a record of, sent or only known.
    /// Read every pass for every linked album: without known members it is
    /// addedAssetIDs itself, not a copy.
    public var recordedAssetIDs: Set<String> {
        guard let known = knownAssetIDs, !known.isEmpty else { return addedAssetIDs }
        return addedAssetIDs.union(known)
    }
}

/// A linked album found with no record of its members, taken as holding
/// every member it has now.
public struct RebaselinedAlbum: Equatable, Sendable {
    public let albumID: String
    public let title: String
    public let count: Int
}

/// Everything the app remembers between launches, keyed by PHAsset and
/// PHAssetCollection local identifiers (stable on one Mac, not across Macs).
public struct BackupState: Codable, Equatable, Sendable {
    public var uploaded: [String: BackupRecord] = [:]
    public var mirrors: [String: AlbumMirror] = [:]
    public var selectedAlbumIDs: Set<String> = []
    /// The Google account the records above belong to; nil until the first
    /// account check (and in state written before accounts were tracked).
    /// Each account has a record of its own (AccountLibrary), so records
    /// are never handed from one account to another.
    public var accountEmail: String?

    public init() {}

    /// Chat items never to be archived: also a Photos item once, or held by
    /// Google before. Apart from the records, so it outlives a forgotten
    /// upload and any later change to the Photos record.
    public var neverArchived: Set<String>?

    /// Assets whose next upload skips gpmc's hash check: Google lost the key
    /// it had given them (see forgetUploads). Optional so state written
    /// before it decodes.
    public var forcedUploads: Set<String>?

    public mutating func recordUpload(assetID: String, mediaKey: String, existing: Bool, at date: Date = Date(), stamp: EditStamp? = nil,
                                      sha1: Data? = nil) {
        forcedUploads?.remove(assetID)
        // A re-uploaded edit that Google stored as a new item goes to the
        // library only. Its linked albums keep the photo recorded, as known
        // rather than added (the new key is not in them): the owner may have
        // taken it out of a shared album by hand, so the new version is never
        // sent there by itself.
        if let previous = uploaded[assetID], previous.mediaKey != mediaKey {
            for (albumID, mirror) in mirrors where mirror.addedAssetIDs.contains(assetID) {
                mirrors[albumID]?.addedAssetIDs.remove(assetID)
                if mirror.googleAlbumID != nil { mirrors[albumID]?.knownAssetIDs = (mirror.knownAssetIDs ?? []).union([assetID]) }
            }
        }
        if let previous = uploaded[assetID], !ChatItems.isItem(assetID),
           previous.mediaKey != mediaKey || previous.sha1 != sha1 {
            keepChatCopies(of: previous)
        }
        uploaded[assetID] = BackupRecord(mediaKey: mediaKey, date: date, existing: existing, editStamp: stamp)
        uploaded[assetID]?.sha1 = sha1
    }

    /// A Photos record is about to change or go, and with it what keeps the
    /// chat copies of its bytes from being archived: keep them for good. Done
    /// only then, as every upload scanning every record would be too slow.
    private mutating func keepChatCopies(of record: BackupRecord) {
        let copies = uploaded.filter { id, chat in
            ChatItems.isItem(id) && (chat.mediaKey == record.mediaKey || (record.sha1 != nil && chat.sha1 == record.sha1))
        }
        if !copies.isEmpty { neverArchived = (neverArchived ?? []).union(copies.keys) }
    }

    /// What the archive step read for records made before the SHA-1 was
    /// kept, and the items it found no file for.
    public mutating func noteArchiveHashes(_ hashes: [String: Data], gone: [String]) {
        for (id, hash) in hashes { uploaded[id]?.sha1 = hash }
        for id in gone { uploaded[id]?.unarchivable = true }
    }

    /// SHA-1s of the records that are not chat items. 2026-12-31: the Mac
    /// keeps a Messages item's SHA-1 since conversation albums; counted here
    /// it would have kept that item itself in the main view.
    var photoHashes: Set<Data> {
        Set(uploaded.lazy.filter { !ChatItems.isItem($0.key) }.compactMap(\.value.sha1))
    }

    public mutating func markArchiveRefused(_ assetIDs: [String], at date: Date) {
        for id in assetIDs { uploaded[id]?.archiveRefused = date }
    }

    /// Google confirmed these left the main view. An upload forgotten and
    /// sent again starts without it.
    public mutating func markArchived(_ assetIDs: some Sequence<String>) {
        for assetID in assetIDs { uploaded[assetID]?.archived = true }
    }

    /// The asset changed but Google's copy is still the right version (a
    /// favourite or a keyword, not an edit): remember the new date only.
    public mutating func refreshStamp(assetID: String, _ stamp: EditStamp) {
        uploaded[assetID]?.editStamp = stamp
    }

    /// Google no longer has these media keys: the album call that was adding
    /// `assetIDs` to `albumID` answered 404 for them. Forget those assets'
    /// uploads (matched by asset, never another asset that shares a key) so
    /// the planner sends them again. Only that album loses them from its
    /// record, since it was adding them anyway; every other album keeps them
    /// recorded and never gets the new key by itself, as the owner may have
    /// taken the photo out of it by hand. Returns the assets forgotten.
    @discardableResult
    public mutating func forgetUploads(withMediaKeys keys: some Sequence<String>, among assetIDs: some Sequence<String>,
                                       reportedBy albumID: String?) -> [String] {
        let gone = Set(keys)
        guard !gone.isEmpty else { return [] }
        let forgotten = Set(assetIDs).filter { uploaded[$0].map { gone.contains($0.mediaKey) } ?? false }.sorted()
        for assetID in forgotten {
            if let record = uploaded[assetID] {
                if !ChatItems.isItem(assetID) {
                    keepChatCopies(of: record)
                } else if record.existing {
                    // The next upload records it as new.
                    neverArchived = (neverArchived ?? []).union([assetID])
                }
            }
            uploaded[assetID] = nil
            forcedUploads = (forcedUploads ?? []).union([assetID])
            if let albumID { mirrors[albumID]?.addedAssetIDs.remove(assetID) }
        }
        return forgotten
    }

    /// The assets among `assetIDs` whose uploaded key is one of `mediaKeys`.
    public func assets(_ assetIDs: [String], withMediaKeys mediaKeys: [String]) -> [String] {
        let keys = Set(mediaKeys)
        return assetIDs.filter { uploaded[$0].map { keys.contains($0.mediaKey) } ?? false }
    }

    /// - Parameter members: the Photos album's visible members, read when
    ///   this call creates the Google album: they may all still go in on a
    ///   later pass or run without counting as re-adds.
    /// - Returns: how many of `assetIDs` went into an album that was linked
    ///   already without being approved, which the run counts against
    ///   BackupPlanner.linkedAlbumAddLimit.
    @discardableResult
    public mutating func recordAlbum(_ albumID: String, googleAlbumID: String, added assetIDs: some Sequence<String>,
                                     members: [String] = []) -> Int {
        var mirror = mirrors[albumID] ?? AlbumMirror()
        let added = Set(assetIDs)
        var approved = mirror.approvedAssetIDs ?? []
        let counted: Int
        if mirror.googleAlbumID == nil {
            approved.formUnion(members)
            counted = 0
        } else {
            counted = added.subtracting(mirror.addedAssetIDs).subtracting(approved).count
        }
        mirror.googleAlbumID = googleAlbumID
        mirror.addedAssetIDs.formUnion(added)
        approved.subtract(mirror.addedAssetIDs)
        mirror.approvedAssetIDs = approved.isEmpty ? nil : approved
        mirror.drop(added, from: \.heldAssetIDs)
        mirrors[albumID] = mirror
        return counted
    }

    /// A run held these members back: they wait for the owner, across runs.
    /// Returns whether any was not held already.
    @discardableResult
    public mutating func holdAlbumAdds(_ albumID: String, assetIDs: some Sequence<String>) -> Bool {
        guard var mirror = mirrors[albumID], mirror.googleAlbumID != nil else { return false }
        let held = mirror.heldAssetIDs ?? []
        let more = held.union(assetIDs).subtracting(mirror.recordedAssetIDs)
        guard more != held else { return false }
        mirror.heldAssetIDs = more.isEmpty ? nil : more
        mirrors[albumID] = mirror
        return true
    }

    /// "Add them": the owner clears held members to go into the album.
    public mutating func approveAlbumAdds(_ albumID: String, assetIDs: some Sequence<String>) {
        guard var mirror = mirrors[albumID] else { return }
        let chosen = Set(assetIDs)
        let approved = (mirror.approvedAssetIDs ?? []).union(chosen).subtracting(mirror.recordedAssetIDs)
        mirror.approvedAssetIDs = approved.isEmpty ? nil : approved
        mirror.drop(chosen, from: \.heldAssetIDs)
        mirrors[albumID] = mirror
    }

    /// "Skip": held members are recorded as known, and never sent.
    public mutating func skipAlbumAdds(_ albumID: String, assetIDs: some Sequence<String>) {
        guard var mirror = mirrors[albumID] else { return }
        let skipped = Set(assetIDs)
        guard !skipped.isEmpty else { return }
        mirror.knownAssetIDs = (mirror.knownAssetIDs ?? []).union(skipped)
        mirror.drop(skipped, from: \.approvedAssetIDs)
        mirror.drop(skipped, from: \.heldAssetIDs)
        mirrors[albumID] = mirror
    }

    /// Guard C: a linked album with no record of what it holds (its members
    /// cleared by a reset, a damaged file or a hand edit) is never refilled.
    /// Re-adding every member would put back photos the owner took out of
    /// the Google album by hand: on 2026-11-05 a cleared state re-added a
    /// whole Apple album to a shared Google album. Each such selected user
    /// album instead takes its current members, hidden ones too, as known,
    /// and only photos that join it later go in. Returns the albums
    /// re-baselined, for the timeline.
    public mutating func rebaselineUnknownMirrors(in albums: [AlbumSnapshot]) -> [RebaselinedAlbum] {
        var rebaselined: [RebaselinedAlbum] = []
        for album in albums where album.kind == .user && selectedAlbumIDs.contains(album.id) {
            guard var mirror = mirrors[album.id], mirror.googleAlbumID != nil, !mirror.hasRecord else { continue }
            // Hidden members too: the listing leaves them out of assetIDs,
            // and one unhidden later must not look newly added.
            let members = Set(album.assetIDs).union(album.hiddenAssetIDs)
            mirror.knownAssetIDs = members
            mirror.approvedAssetIDs = nil
            mirror.heldAssetIDs = nil
            mirrors[album.id] = mirror
            rebaselined.append(RebaselinedAlbum(albumID: album.id, title: album.title, count: members.count))
        }
        return rebaselined
    }

    /// The same selection and album links with no record of what was
    /// uploaded. The links survive: dropping them would make the next run
    /// create a second copy of every mirrored album. So does each album's
    /// membership, which spares re-adding items Google already filed there.
    public func clearingHistory() -> BackupState {
        var fresh = BackupState()
        fresh.selectedAlbumIDs = selectedAlbumIDs
        fresh.mirrors = mirrors
        fresh.accountEmail = accountEmail
        fresh.forcedUploads = forcedUploads
        fresh.neverArchived = neverArchived
        return fresh
    }

    /// Where the next batch for this album should go: the album the first
    /// batch created, or a new one with the Photos album's name.
    public func albumTarget(for albumID: String, title: String) -> AlbumTarget {
        AlbumTarget(id: mirrors[albumID]?.googleAlbumID, name: title)
    }

    /// The target the Mac app sends: split out keys Google no longer has.
    /// Nothing else: no key the album already holds is ever sent again (see
    /// AlbumTarget.splitMissing).
    public func splittingAlbumTarget(for albumID: String, title: String) -> AlbumTarget {
        var target = albumTarget(for: albumID, title: title)
        target.splitMissing = true
        // A chat's album is made once a step: an unanswered create may have
        // made it, and a second album of a chat cannot be told from the first.
        if ChatItems.isChatAlbum(albumID) { target.retryCreate = false }
        return target
    }
}

/// Reads and writes BackupState as JSON, atomically, so a crash mid-write
/// leaves the previous state rather than half a file.
public struct BackupStore: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func load() throws -> BackupState {
        guard FileManager.default.fileExists(atPath: url.path) else { return BackupState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BackupState.self, from: Data(contentsOf: url))
    }

    public func save(_ state: BackupState) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(state).write(to: url, options: .atomic)
    }
}
