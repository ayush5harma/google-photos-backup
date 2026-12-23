import Foundation

public enum AlbumKind: String, Codable, Sendable {
    /// The whole library; never mirrored as an album.
    case allPhotos
    /// A smart album (Favorites, Live Photos, Portrait...); never mirrored.
    case smart
    /// An album the user made; mirrored as a Google Photos album when asked.
    case user
}

/// One Photos album as the planner sees it: identifiers only, newest first.
public struct AlbumSnapshot: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let kind: AlbumKind
    public let assetIDs: [String]
    /// Each asset's PHAsset.modificationDate, read during the same
    /// enumeration; an asset without one is never taken for edited.
    public let modified: [String: Date]
    /// Members Photos marks hidden (PHAsset.isHidden). The listing leaves
    /// hidden photos out of assetIDs; for user albums PhotoLibrary also looks
    /// them up on their own, so a re-baseline records them and one unhidden
    /// later never looks newly added. The planner checks this set as well,
    /// so a change of fetch options can never put a hidden photo in a Google
    /// album or in another account. Members here need not be in assetIDs.
    public let hiddenAssetIDs: Set<String>

    public init(id: String, title: String, kind: AlbumKind, assetIDs: [String], modified: [String: Date] = [:],
                hiddenAssetIDs: Set<String> = []) {
        self.id = id
        self.title = title
        self.kind = kind
        self.assetIDs = assetIDs
        self.modified = modified
        self.hiddenAssetIDs = hiddenAssetIDs
    }

    /// The members that are not hidden, in album order.
    public var visibleAssetIDs: [String] {
        hiddenAssetIDs.isEmpty ? assetIDs : assetIDs.filter { !hiddenAssetIDs.contains($0) }
    }
}

public enum PlannedStep: Equatable, Sendable {
    /// Export and upload these assets; `albumTitle` is set when the album is
    /// mirrored. The Google album id is resolved when the step runs, not
    /// here: the first batch of a new album creates it, and every later batch
    /// in the same run must append to that one rather than create another.
    case upload(albumID: String, albumTitle: String?, assetIDs: [String])
    /// Assets Google already has that are missing from the mirrored album.
    case addToAlbum(albumID: String, albumTitle: String, assetIDs: [String], mediaKeys: [String])
    /// Backed-up assets changed since; each is checked before it is sent.
    case reupload(assetIDs: [String])
}

public struct AlbumProgress: Equatable, Sendable {
    public let total: Int
    public let backedUp: Int

    public var isComplete: Bool { backedUp >= total }
}

public struct BackupSummary: Equatable, Sendable {
    /// Unique assets across the selected albums that Google has.
    public let backedUp: Int
    /// Unique assets across the selected albums still to upload.
    public let pending: Int
    public let selectedAlbums: Int

    public init(backedUp: Int, pending: Int, selectedAlbums: Int) {
        self.backedUp = backedUp
        self.pending = pending
        self.selectedAlbums = selectedAlbums
    }

    public var total: Int { backedUp + pending }
}

/// Photos held back from a Google album that already exists: more than
/// BackupPlanner.linkedAlbumAddLimit would have gone into it at once.
public struct HeldAlbumAdds: Equatable, Sendable, Identifiable {
    public let albumID: String
    public let title: String
    public let assetIDs: [String]

    public var id: String { albumID }

    public init(albumID: String, title: String, assetIDs: [String]) {
        self.albumID = albumID
        self.title = title
        self.assetIDs = assetIDs
    }
}

/// One account's held photos for one album: a row the owner answers with
/// "Add Them" (BackupState.approveAlbumAdds) or "Skip" (skipAlbumAdds).
public struct HeldAlbumNotice: Identifiable, Equatable, Sendable {
    public let account: String
    /// The account's address, when there are several to tell apart.
    public let accountTitle: String?
    public let held: HeldAlbumAdds

    public var id: String { account + "\u{1F}" + held.albumID }
    public var count: Int { held.assetIDs.count }
}

public enum BackupPlanner {
    /// Google Photos takes at most 500 media keys per add-to-album call.
    public static let albumBatchSize = 500

    /// The most photos one run adds by itself to a Google album that was
    /// linked before it. More than that is a bulk re-add far likelier
    /// (a reset record, keys gone dead en masse) than photos the owner put
    /// in the Photos album since, and the app cannot see which members the
    /// owner took out of the Google album: those adds wait for "Add them".
    public static let linkedAlbumAddLimit = 25

    /// Mirrored user albums go first so an asset in one is uploaded straight
    /// into it, then smart albums, then the whole library for the rest.
    static func order(_ albums: [AlbumSnapshot]) -> [AlbumSnapshot] {
        let rank: [AlbumKind: Int] = [.user: 0, .smart: 1, .allPhotos: 2]
        return albums.enumerated()
            .sorted { (rank[$0.element.kind]!, $0.offset) < (rank[$1.element.kind]!, $1.offset) }
            .map(\.element)
    }

    /// The steps that bring Google Photos level with the selected albums.
    ///
    /// - Parameters:
    ///   - excludingAssets: assets that failed earlier in this run; retried
    ///     on the next run, not in a loop within this one.
    ///   - excludingAlbums: albums whose album call failed in this run.
    ///   - reuploadEdits: also plan assets changed since their backup,
    ///     after everything new.
    ///   - uploadsHidden: the account is the primary, whose library may take
    ///     a hidden photo a snapshot lists (never an album). Any other
    ///     account is never sent one, new or edited.
    ///   - albumAddsThisRun: per album, the adds this run already counted
    ///     against linkedAlbumAddLimit (BackupState.recordAlbum's result).
    public static func plan(
        albums: [AlbumSnapshot],
        state: BackupState,
        mirrorAlbums: Bool,
        batchSize: Int,
        excludingAssets: Set<String> = [],
        excludingAlbums: Set<String> = [],
        reuploadEdits: Bool = false,
        uploadsHidden: Bool = false,
        albumAddsThisRun: [String: Int] = [:]
    ) -> [PlannedStep] {
        let steps = planNew(albums: albums, state: state, mirrorAlbums: mirrorAlbums, batchSize: batchSize,
                            excludingAssets: excludingAssets, excludingAlbums: excludingAlbums, uploadsHidden: uploadsHidden,
                            albumAddsThisRun: albumAddsThisRun)
        guard reuploadEdits else { return steps }
        let changed = changedAssets(albums: albums, state: state, excluding: excludingAssets, includingHidden: uploadsHidden)
        return steps + changed.chunked(max(1, batchSize)).map { .reupload(assetIDs: $0) }
    }

    /// What to do with an asset changed since its backup, once its current
    /// resources are known. An asset that is unedited now changed only in
    /// its metadata (a favourite, a keyword, Photos' own analysis) unless it
    /// was uploaded edited, which means an edit was reverted. That includes
    /// uploads from before stamps (nil): nearly all were unedited, and
    /// re-exporting every one on its first metadata change would cost far
    /// more than the rare reverted edit it might catch.
    /// An asset edited then and now is the same edit when its edit identity
    /// (a hash of the adjustment data) is unchanged: only the stamp moves, so
    /// a favourite costs no download, and a re-render with new bytes cannot
    /// put a second copy in Google Photos. Without identities to compare it
    /// uploads, and gpmc's hash check answers "existing" when Google already
    /// has those bytes.
    public enum EditAction: Equatable, Sendable {
        case refreshStamp
        case upload
    }

    public static func editAction(was stamp: EditStamp?, isEdited: Bool, editIdentity: String?) -> EditAction {
        guard isEdited else { return stamp?.edited == true ? .upload : .refreshStamp }
        guard stamp?.edited == true, let before = stamp?.editIdentity, let now = editIdentity else { return .upload }
        return before == now ? .refreshStamp : .upload
    }

    /// Selected assets backed up before stamps were kept, with their date
    /// now. Stamping them with it means later edits are noticed; an edit
    /// made before this point is not (it never was).
    public static func unstampedAssets(albums: [AlbumSnapshot], state: BackupState) -> [String: Date] {
        var result: [String: Date] = [:]
        for album in albums where state.selectedAlbumIDs.contains(album.id) {
            for id in album.assetIDs where result[id] == nil && !isMessagesItem(id) {
                guard let record = state.uploaded[id], record.editStamp == nil, let date = album.modified[id] else { continue }
                result[id] = date
            }
        }
        return result
    }

    /// Selected, backed-up assets whose date moved past their stamp, once
    /// each, in album order. Whole seconds only: state.json keeps no
    /// fractions, so a stamp read back can be up to a second earlier than
    /// the date it was made from.
    static func changedAssets(albums: [AlbumSnapshot], state: BackupState, excluding: Set<String>,
                              includingHidden: Bool) -> [String] {
        var seen = excluding
        var changed: [String] = []
        for album in order(albums) where state.selectedAlbumIDs.contains(album.id) {
            for id in members(of: album, includingHidden: includingHidden) where !seen.contains(id) && !isMessagesItem(id) {
                guard let stamp = state.uploaded[id]?.editStamp, let current = album.modified[id] else { continue }
                seen.insert(id)
                if wholeSeconds(current) > wholeSeconds(stamp.modified) { changed.append(id) }
            }
        }
        return changed
    }

    private static func wholeSeconds(_ date: Date) -> Double {
        date.timeIntervalSinceReferenceDate.rounded(.down)
    }

    private static func isMessagesItem(_ id: String) -> Bool {
        id.hasPrefix("messages:")
    }

    /// The members an account may be sent and is counted against: every
    /// one for the primary, the visible ones for any other account.
    private static func members(of album: AlbumSnapshot, includingHidden: Bool) -> [String] {
        includingHidden ? album.assetIDs : album.visibleAssetIDs
    }

    private static func planNew(
        albums: [AlbumSnapshot],
        state: BackupState,
        mirrorAlbums: Bool,
        batchSize: Int,
        excludingAssets: Set<String>,
        excludingAlbums: Set<String>,
        uploadsHidden: Bool,
        albumAddsThisRun: [String: Int]
    ) -> [PlannedStep] {
        let batchSize = max(1, batchSize)
        var planned = excludingAssets
        var steps: [PlannedStep] = []

        for album in order(albums) where state.selectedAlbumIDs.contains(album.id) {
            let mirrored = mirrorAlbums && album.kind == .user && !excludingAlbums.contains(album.id)
            let toUpload = members(of: album, includingHidden: uploadsHidden).filter { state.uploaded[$0] == nil && !planned.contains($0) }
            planned.formUnion(toUpload)
            // The rest go to the library only: hidden members, members a
            // linked album already had when it was linked, and held ones.
            let admitted = mirrored ? admission(album, state: state, addsThisRun: albumAddsThisRun[album.id] ?? 0).admitted : []
            let intoAlbum = toUpload.filter { admitted.contains($0) }
            let libraryOnly = toUpload.filter { !admitted.contains($0) }
            for batch in intoAlbum.chunked(batchSize) {
                steps.append(.upload(albumID: album.id, albumTitle: album.title, assetIDs: batch))
            }
            for batch in libraryOnly.chunked(batchSize) {
                steps.append(.upload(albumID: album.id, albumTitle: nil, assetIDs: batch))
            }

            guard mirrored else { continue }
            let added = state.mirrors[album.id]?.addedAssetIDs ?? []
            let toAdd = album.visibleAssetIDs.filter { admitted.contains($0) && state.uploaded[$0] != nil && !added.contains($0) }
            for batch in toAdd.chunked(albumBatchSize) {
                steps.append(.addToAlbum(albumID: album.id, albumTitle: album.title, assetIDs: batch,
                                         mediaKeys: batch.compactMap { state.uploaded[$0]?.mediaKey }))
            }
        }
        return steps
    }

    struct AlbumAdmission: Equatable {
        /// May go into the Google album in this pass.
        var admitted: Set<String>
        /// Would go in, but wait for the owner, in album order.
        var held: [String]
    }

    /// The members of a mirrored album that may go into its Google album:
    /// never a hidden one; for an album not created yet, every other one;
    /// for a linked album, only those that joined the Photos album since
    /// (the app cannot see what the owner took out of the Google album, so
    /// what it has a record of is never sent again), and of those no more
    /// than linkedAlbumAddLimit in one run unless approved; past it, every
    /// unapproved one is held. A linked album with no record at all takes
    /// nothing: rebaselineUnknownMirrors gives it one before planning, and
    /// the planner never refills it meanwhile.
    static func admission(_ album: AlbumSnapshot, state: BackupState, addsThisRun: Int) -> AlbumAdmission {
        let visible = album.visibleAssetIDs
        guard let mirror = state.mirrors[album.id], mirror.googleAlbumID != nil else {
            return AlbumAdmission(admitted: Set(visible), held: [])
        }
        guard mirror.hasRecord else { return AlbumAdmission(admitted: [], held: []) }
        let recorded = mirror.recordedAssetIDs
        let newcomers = visible.filter { !recorded.contains($0) }
        let approved = mirror.approvedAssetIDs ?? []
        // Held by an earlier run: they wait for the owner whatever the count.
        let kept = mirror.heldAssetIDs ?? []
        let counted = newcomers.filter { !approved.contains($0) && !kept.contains($0) }
        let overLimit = !counted.isEmpty && counted.count + addsThisRun > linkedAlbumAddLimit
        let held = newcomers.filter { !approved.contains($0) && (kept.contains($0) || overLimit) }
        let waiting = Set(held)
        return AlbumAdmission(admitted: Set(newcomers.filter { !waiting.contains($0) }), held: held)
    }

    /// The photos waiting for the owner, per selected album that already
    /// has a Google album, in planning order. Only meaningful while albums
    /// are mirrored.
    public static func heldAlbumAdds(albums: [AlbumSnapshot], state: BackupState,
                                     albumAddsThisRun: [String: Int] = [:]) -> [HeldAlbumAdds] {
        order(albums).compactMap { album in
            guard album.kind == .user, state.selectedAlbumIDs.contains(album.id) else { return nil }
            let held = admission(album, state: state, addsThisRun: albumAddsThisRun[album.id] ?? 0).held
            return held.isEmpty ? nil : HeldAlbumAdds(albumID: album.id, title: album.title, assetIDs: held)
        }
    }

    /// Every account's held photos, in account order. Empty while albums are
    /// not mirrored.
    /// - Parameters:
    ///   - selection: the shared selection; a record's own copy may be stale.
    ///   - record: an account's record, nil when it has none.
    public static func heldAlbumNotices(albums: [AlbumSnapshot], accounts: [BackupAccount], selection: Set<String>,
                                        mirrorAlbums: Bool, record: (String) -> BackupState?) -> [HeldAlbumNotice] {
        guard mirrorAlbums else { return [] }
        return accounts.flatMap { account -> [HeldAlbumNotice] in
            guard var state = record(account.id) else { return [] }
            state.selectedAlbumIDs = selection
            return heldAlbumAdds(albums: albums, state: state).map {
                HeldAlbumNotice(account: account.id, accountTitle: accounts.count > 1 ? account.title : nil, held: $0)
            }
        }
    }

    /// The album id of a hand-picked upload step: the only steps whose
    /// assets may include hidden photos, because the owner chose them.
    public static let pickedAlbumID = "picked"

    /// A manual pick: upload whatever Google does not have yet, no album.
    public static func plan(picked assetIDs: [String], state: BackupState, batchSize: Int) -> [PlannedStep] {
        var seen = Set<String>()
        let toUpload = assetIDs.filter { state.uploaded[$0] == nil && seen.insert($0).inserted }
        return toUpload.chunked(max(1, batchSize)).map { .upload(albumID: pickedAlbumID, albumTitle: nil, assetIDs: $0) }
    }

    /// - Parameter includingHidden: the primary's count; any other account
    ///   is never sent a hidden photo, so it never counts one.
    public static func progress(of album: AlbumSnapshot, state: BackupState, includingHidden: Bool = false) -> AlbumProgress {
        let members = members(of: album, includingHidden: includingHidden)
        return AlbumProgress(total: members.count, backedUp: members.reduce(0) { $0 + (state.uploaded[$1] == nil ? 0 : 1) })
    }

    /// - Parameter includingHidden: as for `progress(of:state:includingHidden:)`.
    public static func summary(albums: [AlbumSnapshot], state: BackupState, includingHidden: Bool = false) -> BackupSummary {
        let selected = albums.filter { state.selectedAlbumIDs.contains($0.id) }
        var assets = Set<String>()
        for album in selected { assets.formUnion(members(of: album, includingHidden: includingHidden)) }
        let backedUp = assets.reduce(0) { $0 + (state.uploaded[$1] == nil ? 0 : 1) }
        return BackupSummary(backedUp: backedUp, pending: assets.count - backedUp, selectedAlbums: selected.count)
    }
}

extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
