import Foundation

/// Conversations whose photos and videos go into an album each.
public enum MessagesChatBackup {
    public static let albumPrefix = "messages-chat:"
    public static let itemPrefix = "messages:"

    public static func albumID(for key: String) -> String { albumPrefix + key }

    public static func isChatAlbum(_ albumID: String) -> Bool { albumID.hasPrefix(albumPrefix) }

    public static func chatKey(of albumID: String) -> String? {
        isChatAlbum(albumID) ? String(albumID.dropFirst(albumPrefix.count)) : nil
    }

    public static func isItem(_ id: String) -> Bool { id.hasPrefix(itemPrefix) }

    /// Of a waiting batch's ids, the ones that may no longer go: read only
    /// for conversations that are off now, or no longer queued at all. A
    /// newer read drops an off conversation's items from the queue while
    /// their batch waits, so "not queued" must not read as "still on". With
    /// all Messages media on every item goes.
    public static func turnedOff(_ ids: [String], queued: [MessagesMediaItem], on: Set<String>, allMedia: Bool) -> Set<String> {
        guard !allMedia else { return [] }
        let wanted = Set(queued.lazy.filter { $0.chats.isEmpty || !$0.chats.isDisjoint(with: on) }.map(\.id))
        return Set(ids).subtracting(wanted)
    }
}

/// Why the library could not be read. No case carries a path, a name or an
/// identifier: each would name a person.
public enum MessagesChatReadError: Error, Equatable, Sendable {
    case needsFullDiskAccess, databaseMissing, snapshotFailed, databaseUnreadable
}

/// Attachments that are not sent, by reason.
public struct MessagesChatSkips: Equatable, Sendable {
    /// A photo or video row with no file here: never downloaded, deleted
    /// since, or empty.
    public var notOnThisMac = 0
    public var sticker = 0
    /// `attachment.hide_attachment`.
    public var hidden = 0
    /// Not a photo or video by extension.
    public var otherType = 0
    /// A path or symlink leading out of the attachments folder.
    public var outsideFolder = 0
    public var unreadable = 0

    public init(notOnThisMac: Int = 0, sticker: Int = 0, hidden: Int = 0, otherType: Int = 0, outsideFolder: Int = 0,
                unreadable: Int = 0) {
        self.notOnThisMac = notOnThisMac
        self.sticker = sticker
        self.hidden = hidden
        self.otherType = otherType
        self.outsideFolder = outsideFolder
        self.unreadable = unreadable
    }
}

/// A conversation with at least one photo or video.
public struct MessagesChat: Equatable, Sendable, Identifiable {
    /// A hash of the chat's identifier: what app state may keep.
    public let key: String
    public var id: String { key }
    /// Shown only on the Conversations list and as the album title.
    public internal(set) var name: String?
    public internal(set) var albumTitle: String
    public internal(set) var isGroup: Bool
    /// Distinct by content when the chat is wanted, by file when not.
    public internal(set) var photos: Int
    public internal(set) var videos: Int
    public internal(set) var skipped: MessagesChatSkips
    /// The newest photo or video message, to sort the list.
    public internal(set) var latest: Date?

    public init(key: String, name: String?, albumTitle: String, isGroup: Bool, photos: Int, videos: Int,
                skipped: MessagesChatSkips, latest: Date?) {
        self.key = key
        self.name = name
        self.albumTitle = albumTitle
        self.isGroup = isGroup
        self.photos = photos
        self.videos = videos
        self.skipped = skipped
        self.latest = latest
    }
}

extension MessagesChat {
    /// The row's name on the Conversations list.
    public var displayName: String { name ?? "Conversation \(key.prefix(6))" }

    /// What the row says it holds. What is not on this Mac is said apart:
    /// it is neither sent nor a failure.
    public var countsText: String {
        let held = "\(photos.formatted()) \(photos == 1 ? "photo" : "photos"), \(videos.formatted()) \(videos == 1 ? "video" : "videos")"
        return skipped.notOnThisMac > 0 ? "\(held), \(skipped.notOnThisMac.formatted()) not on this Mac" : held
    }
}

public enum MessagesChatList {
    public static func matching(_ search: String, in chats: [MessagesChat]) -> [MessagesChat] {
        let wanted = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return chats }
        return chats.filter { $0.displayName.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

/// One photo or video by its content, however many conversations carried it.
public struct MessagesChatItem: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case photo, video }

    /// The id `MessagesMediaScanner` gives these bytes, so nothing already
    /// uploaded is sent again.
    public let id: String
    /// The path can name a person's file: never stored or logged.
    public let url: URL
    public let filename: String
    public let kind: Kind
    /// The earliest message that carried these bytes, in any wanted chat.
    public internal(set) var date: Date?
    public let modified: Date
    public let bytes: Int64
    public internal(set) var chatKeys: Set<String>

    public var timestamp: Date { date ?? modified }
    public var contentHash: String { String(id.dropFirst(MessagesChatBackup.itemPrefix.count)) }

    public init(id: String, url: URL, filename: String, kind: Kind, date: Date?, modified: Date, bytes: Int64,
                chatKeys: Set<String>) {
        self.id = id
        self.url = url
        self.filename = filename
        self.kind = kind
        self.date = date
        self.modified = modified
        self.bytes = bytes
        self.chatKeys = chatKeys
    }
}

public struct MessagesChatReport: Equatable, Sendable {
    /// Every conversation with a photo or video row, its file here or not;
    /// newest first, then by key.
    public let chats: [MessagesChat]
    /// Of wanted chats only.
    public let items: [MessagesChatItem]
    /// Of every conversation, also those with nothing to list.
    public let skipped: MessagesChatSkips
    /// Hashes of the files seen now, for the next read.
    public let known: [WhatsAppFileStamp: String]
    public let hashed: Int
    /// The wanted chats whose files were read.
    public let covered: Set<String>
    private let index: [String: Int]

    public init(chats: [MessagesChat], items: [MessagesChatItem], skipped: MessagesChatSkips,
                known: [WhatsAppFileStamp: String], hashed: Int, covered: Set<String>) {
        self.chats = chats
        self.items = items
        self.skipped = skipped
        self.known = known
        self.hashed = hashed
        self.covered = covered
        index = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Each conversation in `on` that has an item, as an album, newest first
    /// as every AlbumSnapshot is.
    public func albums(on: Set<String>) -> [AlbumSnapshot] {
        var members: [String: [MessagesChatItem]] = [:]
        for item in items {
            for key in item.chatKeys where on.contains(key) { members[key, default: []].append(item) }
        }
        return chats.compactMap { chat in
            guard let items = members[chat.key] else { return nil }
            let ids = items.sorted { ($0.timestamp, $1.id) > ($1.timestamp, $0.id) }.map(\.id)
            return AlbumSnapshot(id: MessagesChatBackup.albumID(for: chat.key), title: chat.albumTitle, kind: .user, assetIDs: ids)
        }
    }

    public func item(_ id: String) -> MessagesChatItem? {
        index[id].map { items[$0] }
    }
}
