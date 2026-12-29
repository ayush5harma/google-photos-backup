import Foundation

/// What one read of the folder offers a run.
public struct WhatsAppSource: Equatable, Sendable {
    public let chats: [WhatsAppChat]
    public let items: [WhatsAppMediaItem]
    /// The chats whose files this read opened.
    private let covered: Set<String>
    /// No file of those chats failed to open, so an item that is not here is
    /// not in the folder.
    public let isComplete: Bool
    private let index: [String: Int]

    public init(chats: [WhatsAppChat], items: [WhatsAppMediaItem], covered: Set<String>? = nil, isComplete: Bool = true) {
        self.chats = chats
        self.items = items
        self.covered = covered ?? Set(chats.map(\.key))
        self.isComplete = isComplete
        index = Dictionary(items.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }

    public init(report: WhatsAppScanReport) {
        self.init(chats: report.listedChats, items: report.items, covered: report.covered,
                  isComplete: report.openFailures == 0)
    }

    /// Whether every chat that is on, of those there are, has its items here:
    /// a chat turned on since the read needs another.
    public func covers(_ on: Set<String>) -> Bool {
        on.intersection(chats.map(\.key)).isSubset(of: covered)
    }

    public func item(_ id: String) -> WhatsAppMediaItem? {
        index[id].map { items[$0] }
    }

    /// Each chat that is on as an album, its items newest first, so that the
    /// planner and the record treat it like any other album. An item in two
    /// of them is uploaded once and goes into both.
    public func albums(on: Set<String>) -> [AlbumSnapshot] {
        var members: [String: [WhatsAppMediaItem]] = [:]
        for item in items {
            for key in item.chatKeys where on.contains(key) { members[key, default: []].append(item) }
        }
        return chats.compactMap { chat in
            guard let items = members[chat.key] else { return nil }
            let ids = items.sorted { ($0.timestamp, $0.id) > ($1.timestamp, $1.id) }.map(\.id)
            return AlbumSnapshot(id: WhatsAppBackup.albumID(for: chat.key), title: chat.albumTitle, kind: .user, assetIDs: ids)
        }
    }
}

/// What a run does about WhatsApp once it has tried to read it.
public enum WhatsAppReadOutcome: Equatable, Sendable {
    case take
    /// Stopped, forgotten or switched off meanwhile: nothing to say.
    case quiet
    case unreadable

    public init(ready: Bool, stopped: Bool, wanted: Bool) {
        self = stopped || !wanted ? .quiet : ready ? .take : .unreadable
    }

    /// With about half a minute in all, a run starts no read of its own.
    public static func mayRead(shortTurn: Bool, ready: Bool) -> Bool { !shortTurn || ready }
}

/// Photos are planned and sent first, so that reading a large WhatsApp folder
/// never holds them up: chats join a run when Photos have nothing left, or can
/// do no more.
public struct WhatsAppTurn: Equatable, Sendable {
    public private(set) var includesChats = false

    public init() {}

    /// Asked after a pass that had nothing to send, or sent nothing: whether
    /// to go round again with the chats.
    public mutating func bringInChats(wanted: Bool) -> Bool {
        guard wanted, !includesChats else { return false }
        includesChats = true
        return true
    }
}

/// The WhatsApp source, counted in items.
public struct WhatsAppCounts: Equatable, Sendable {
    /// In every account a run goes to.
    public let uploaded: Int
    public let waiting: Int
    public let failed: Int

    public init(uploaded: Int, waiting: Int, failed: Int) {
        self.uploaded = uploaded
        self.waiting = waiting
        self.failed = failed
    }
}

/// How chat albums go through the planner and an account's record. Their ids
/// are never part of the saved selection: the WhatsApp switches choose them,
/// and "Mirror albums" has no say.
public enum WhatsAppBackup {
    private static let albumPrefix = "whatsapp-chat:"

    public static func albumID(for chatKey: String) -> String { albumPrefix + chatKey }
    public static func isChatAlbum(_ albumID: String) -> Bool { albumID.hasPrefix(albumPrefix) }
    public static func chatKey(of albumID: String) -> String? {
        isChatAlbum(albumID) ? String(albumID.dropFirst(albumPrefix.count)) : nil
    }
    public static func isItem(_ assetID: String) -> Bool { assetID.hasPrefix("whatsapp:") }

    /// How the timeline, a log or a notification refers to an album: a chat
    /// is never named there.
    public static func spokenTitle(albumID: String, title: String) -> String {
        isChatAlbum(albumID) ? "a WhatsApp chat" : "\u{201C}\(title)\u{201D}"
    }

    private static func selecting(_ state: BackupState, _ albums: [AlbumSnapshot]) -> BackupState {
        var state = state
        state.selectedAlbumIDs = Set(albums.map(\.id))
        return state
    }

    /// One account's steps for the chat albums.
    public static func plan(albums: [AlbumSnapshot], state: BackupState, batchSize: Int, excludingAssets: Set<String>,
                            excludingAlbums: Set<String>, albumAddsThisRun: [String: Int]) -> [PlannedStep] {
        BackupPlanner.plan(albums: albums, state: selecting(state, albums), mirrorAlbums: true, batchSize: batchSize,
                           excludingAssets: excludingAssets, excludingAlbums: excludingAlbums,
                           uploadsHidden: false, albumAddsThisRun: albumAddsThisRun)
    }

    public static func heldAdds(albums: [AlbumSnapshot], state: BackupState,
                                albumAddsThisRun: [String: Int] = [:]) -> [HeldAlbumAdds] {
        BackupPlanner.heldAlbumAdds(albums: albums, state: selecting(state, albums), albumAddsThisRun: albumAddsThisRun)
    }

    public static func heldNotices(albums: [AlbumSnapshot], accounts: [BackupAccount],
                                   record: (String) -> BackupState?) -> [HeldAlbumNotice] {
        BackupPlanner.heldAlbumNotices(albums: albums, accounts: accounts, selection: Set(albums.map(\.id)),
                                       mirrorAlbums: true, record: record)
    }

    /// BackupState.rebaselineUnknownMirrors for the chat albums.
    public static func rebaseline(_ state: inout BackupState, albums: [AlbumSnapshot]) -> [RebaselinedAlbum] {
        let saved = state.selectedAlbumIDs
        state.selectedAlbumIDs = Set(albums.map(\.id))
        defer { state.selectedAlbumIDs = saved }
        return state.rebaselineUnknownMirrors(in: albums)
    }

    /// `photos` with the chats' items added. The album count stays the Photos
    /// albums'.
    public static func summary(_ photos: BackupSummary, chats albums: [AlbumSnapshot], state: BackupState) -> BackupSummary {
        let items = Set(albums.flatMap(\.assetIDs))
        let backedUp = items.count { state.uploaded[$0] != nil }
        return BackupSummary(backedUp: photos.backedUp + backedUp, pending: photos.pending + items.count - backedUp,
                             selectedAlbums: photos.selectedAlbums)
    }

    public static func counts(albums: [AlbumSnapshot], records: [BackupState], failed: Set<String>) -> WhatsAppCounts {
        let items = Set(albums.flatMap(\.assetIDs))
        let uploaded = records.isEmpty ? [] : items.filter { id in records.allSatisfy { $0.uploaded[id] != nil } }
        let failedCount = items.subtracting(uploaded).intersection(failed).count
        return WhatsAppCounts(uploaded: uploaded.count, waiting: items.count - uploaded.count - failedCount, failed: failedCount)
    }
}
