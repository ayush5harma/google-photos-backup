import Foundation

/// Why a picked folder could not be read. No case carries a path: it would
/// name a chat, and the folder names hold phone numbers.
public enum WhatsAppReadError: Error, Equatable, Sendable {
    /// No ChatStorage.sqlite in the folder or in the WhatsApp folder inside it.
    case noData
    /// The folder itself cannot be listed.
    case unreadable
    /// The private copy of the database could not be made.
    case snapshotFailed
    /// The copy is not a database this reader understands.
    case databaseUnreadable
}

public enum WhatsAppMediaKind: Equatable, Sendable {
    case photo, video
}

/// Media rows that are not sent, by reason.
public struct WhatsAppSkips: Equatable, Sendable {
    /// Never downloaded (most rows), deleted since, or empty.
    public var noLocalFile: Int
    public var sticker: Int
    /// Voice notes, documents and anything else that is no photo or video.
    public var otherType: Int
    /// A path, or a symlink, that leads out of the data folder.
    public var outsideFolder: Int
    /// The file is there and could not be opened.
    public var unreadable: Int

    public init(noLocalFile: Int = 0, sticker: Int = 0, otherType: Int = 0, outsideFolder: Int = 0, unreadable: Int = 0) {
        self.noLocalFile = noLocalFile
        self.sticker = sticker
        self.otherType = otherType
        self.outsideFolder = outsideFolder
        self.unreadable = unreadable
    }
}

/// A chat with at least one media row.
public struct WhatsAppChat: Equatable, Sendable {
    /// A hash of the chat's address: what app state may keep.
    public let key: String
    public internal(set) var name: String?
    public internal(set) var albumTitle: String
    public internal(set) var photos: Int
    public internal(set) var videos: Int
    public internal(set) var skipped: WhatsAppSkips
    public internal(set) var isArchived = false
    public internal(set) var isHidden = false
    public internal(set) var isRemoved = false

    /// Hidden and removed chats are left out of everything: their files are
    /// not read and their names not carried out of the database. An archived
    /// chat is a chat like any other.
    public var isLeftOut: Bool { isHidden || isRemoved }
}

/// One photo or video by its content, however many chats it was sent in: it
/// is uploaded once and goes into the album of each.
public struct WhatsAppMediaItem: Equatable, Sendable {
    public let id: String
    /// Inside the picked folder. The path holds the chat's address: never
    /// stored or logged.
    public let url: URL
    public let kind: WhatsAppMediaKind
    /// The earliest message that carried these bytes.
    public internal(set) var date: Date?
    /// The file's own time, for a message that has no date.
    public let modified: Date
    public let bytes: Int64
    public internal(set) var chatKeys: Set<String>

    public var contentHash: String { String(id.dropFirst("whatsapp:".count)) }
    /// What the item is dated in Google Photos.
    public var timestamp: Date { date ?? modified }

    public enum FileCheck: Equatable, Sendable {
        /// The bytes that were read; ready to send.
        case ready
        /// WhatsApp removed it since.
        case gone
        /// Other bytes now: they are not this item.
        case changed
        case unreadable
    }

    /// Looks at the file again just before it is sent. The id is a hash of
    /// what was read, so other bytes must never be recorded under it.
    public func check() -> FileCheck {
        guard FileManager.default.fileExists(atPath: url.path) else { return .gone }
        guard let hash = MessagesMediaScanner.contentHash(of: url) else { return .unreadable }
        return hash == contentHash ? .ready : .changed
    }
}

/// A file as it was when it was hashed. A change of size or modification time
/// hashes it again. The path is kept hashed because it holds a phone number.
public struct WhatsAppFileStamp: Hashable, Codable, Sendable {
    let path: String
    let bytes: Int
    let modified: Double
}

public struct WhatsAppScanReport: Equatable, Sendable {
    public let chats: [WhatsAppChat]
    public let items: [WhatsAppMediaItem]
    public let skipped: WhatsAppSkips
    /// Content hashes of the files seen now, to hand to the next read.
    public let known: [WhatsAppFileStamp: String]
    /// Files hashed by this read, the rest having been known.
    public let hashed: Int
    /// Photo and video files of the listed chats that are there.
    public let files: Int
    /// Files of a chat that is on that could not be opened.
    public let openFailures: Int
    /// The listed chats whose files were read: only they have items.
    public let covered: Set<String>

    /// The chats a person can choose from.
    public var listedChats: [WhatsAppChat] { WhatsAppChatList.listed(chats) }
    /// Hidden and removed chats that have media.
    public var leftOutChats: Int { chats.count(where: \.isLeftOut) }
}

public enum WhatsAppDataFolder {
    /// WhatsApp's and WhatsApp Business's app group folders. With both inside
    /// the picked folder, the first is read.
    public static let names = ["group.net.whatsapp.WhatsApp.shared", "group.net.whatsapp.WhatsAppSMB.shared"]
    static let databaseName = "ChatStorage.sqlite"

    /// The data folder for what the person picked: that folder, or the one
    /// of the two above directly inside it.
    public static func resolve(_ picked: URL) throws -> URL {
        // Listed first: a folder that cannot be opened answers "no such file"
        // to every lookup in it, which would read as a wrong folder.
        guard (try? FileManager.default.contentsOfDirectory(atPath: picked.path)) != nil else {
            throw WhatsAppReadError.unreadable
        }
        let root = picked.resolvingSymlinksInPath()
        for folder in [root] + names.map({ root.appendingPathComponent($0, isDirectory: true) }) {
            let database = folder.appendingPathComponent(databaseName)
            if FileManager.default.fileExists(atPath: database.path), isInside(database.resolvingSymlinksInPath(), root) {
                return folder
            }
        }
        throw WhatsAppReadError.noData
    }

    static func isInside(_ file: URL, _ folder: URL) -> Bool {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return file.standardizedFileURL.path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}

/// Reads the photos and videos of a WhatsApp data folder: the files of the
/// chats that are wanted are hashed, the other chats are only counted.
/// Nothing is written into the folder and the live database is never opened.
/// Of the database only the chat's address and name and each media message's
/// type, date and file path are selected: never any message text.
public struct WhatsAppMediaReader: Sendable {
    private let picked: URL
    private let temporaryDirectory: URL
    private let known: [WhatsAppFileStamp: String]
    private let wants: @Sendable (String) -> Bool
    private let checkpointSeconds: TimeInterval
    private let now: @Sendable () -> TimeInterval
    /// How a database file is copied: a test changes the database under it.
    var copyFile: @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }
    private let checkpoint: (@Sendable ([WhatsAppFileStamp: String]) -> Void)?

    /// `known` is the last report's: files it names are not hashed again. A
    /// row cursor would not do, because an old message's file can be
    /// downloaded at any time later. `wants` says, by chat key, whose files
    /// are opened, and is asked before each one. `checkpoint` is handed the hashes about every
    /// `checkpointSeconds` of hashing and when the scan is cut off, so that the next one carries on.
    public init(picked: URL, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                known: [WhatsAppFileStamp: String] = [:], wants: @escaping @Sendable (String) -> Bool = { _ in true },
                checkpoint: (@Sendable ([WhatsAppFileStamp: String]) -> Void)? = nil, checkpointSeconds: TimeInterval = 10,
                now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.picked = picked
        self.temporaryDirectory = temporaryDirectory
        self.known = known
        self.wants = wants
        self.checkpointSeconds = checkpointSeconds
        self.now = now
        self.checkpoint = checkpoint
    }

    private struct Row {
        let session: Int64
        let address: String?
        let name: String?
        let type: Int64
        let date: Double?
        let path: String?
        let isArchived: Bool
        let isHidden: Bool
        let isRemoved: Bool
    }

    private static let stickerType: Int64 = 15
    private static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    private static let snapshotPrefix = "photos-backup-whatsapp-"
    /// The copies this process is reading now, which the sweep leaves.
    private static let inUse = InUse()

    private final class InUse: @unchecked Sendable {
        private let lock = NSLock()
        private var names: Set<String> = []
        func add(_ name: String) { lock.withLock { _ = names.insert(name) } }
        func remove(_ name: String) { lock.withLock { _ = names.remove(name) } }
        func contains(_ name: String) -> Bool { lock.withLock { names.contains(name) } }
    }

    /// Removes database copies left by a scan the app was killed in. Called at
    /// launch and by each scan. Unlike MessagesSnapshot.sweep it does not wait
    /// for a copy to age: only this app writes into its temporary folder, and
    /// the copy holds every message.
    public static func sweep(in temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temporaryDirectory.path)) ?? []
        for name in names where name.hasPrefix(snapshotPrefix) && !inUse.contains(name) {
            try? FileManager.default.removeItem(at: temporaryDirectory.appendingPathComponent(name))
        }
    }

    /// Runs `copy` until the files stood still from before it to after it: a
    /// database and its log copied one after the other can otherwise be from
    /// two moments. MessagesSnapshot uses SQLite's own backup for this; here
    /// the live database is never opened.
    static func copyUnchanged(_ sources: [URL], attempts: Int = 3, copy: () throws -> Void) throws {
        func states() -> [[Double]?] {
            // Not URL.resourceValues, which answers from its cache.
            sources.map { source in
                guard let values = try? FileManager.default.attributesOfItem(atPath: source.path) else { return nil }
                return [(values[.size] as? NSNumber)?.doubleValue ?? -1,
                        (values[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? -1]
            }
        }
        for _ in 0..<attempts {
            let before = states()
            try copy()
            if states() == before { return }
        }
        throw WhatsAppReadError.snapshotFailed
    }

    /// Stops with CancellationError when the task it runs in is cancelled.
    public func scan() throws -> WhatsAppScanReport {
        Self.sweep(in: temporaryDirectory)
        let folder = try WhatsAppDataFolder.resolve(picked)
        let messages = folder.appendingPathComponent("Message", isDirectory: true)
        // A database without its media would read as a folder of no media,
        // and take the place of a good one.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: messages.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw WhatsAppReadError.noData
        }
        guard (try? FileManager.default.contentsOfDirectory(atPath: messages.path)) != nil else {
            throw WhatsAppReadError.unreadable
        }
        let rows = try rows(in: folder)
        func chatKey(_ row: Row) -> String { AccountLibrary.reference(for: row.address ?? "session:\(row.session)") }
        // An address can have several sessions: one that is neither hidden nor
        // removed lists the chat, with that session's media alone.
        let live = Set(rows.filter { !$0.isHidden && !$0.isRemoved }.map(chatKey))

        var chats: [String: WhatsAppChat] = [:]
        var chatOrder: [String] = []
        var seenInChat: [String: Set<String>] = [:]
        var items: [String: WhatsAppMediaItem] = [:]
        var itemOrder: [String] = []
        var total = WhatsAppSkips()
        var seen: [WhatsAppFileStamp: String] = [:]
        var hashed = 0
        var saved = now()
        var openFailures = 0
        var opened: Set<String> = []
        var passedBy: Set<String> = []
        var files: Set<String> = []
        var filesInChat: [String: Set<String>] = [:]

        for row in rows {
            if Task.isCancelled {
                checkpoint?(seen)
                throw CancellationError()
            }
            let key = chatKey(row)
            if chats[key] == nil {
                chats[key] = WhatsAppChat(key: key, name: nil, albumTitle: "", photos: 0, videos: 0, skipped: WhatsAppSkips())
                chatOrder.append(key)
            }
            if row.isHidden || row.isRemoved {
                if !live.contains(key) {
                    if row.isHidden { chats[key]?.isHidden = true }
                    if row.isRemoved { chats[key]?.isRemoved = true }
                    if row.isArchived { chats[key]?.isArchived = true }
                }
                continue
            }
            if row.isArchived { chats[key]?.isArchived = true }
            // Asked for every file: a switch can be turned off mid-read.
            let isWanted = wants(key)
            if isWanted { opened.insert(key) } else { passedBy.insert(key) }
            if chats[key]?.name == nil { chats[key]?.name = WhatsAppAlbumTitle.cleaned(row.name) }
            func skip(_ reason: WritableKeyPath<WhatsAppSkips, Int>) {
                total[keyPath: reason] += 1
                chats[key]?.skipped[keyPath: reason] += 1
            }

            if row.type == Self.stickerType { skip(\.sticker); continue }
            guard let path = row.path, !path.isEmpty else { skip(\.noLocalFile); continue }
            // WhatsApp never writes "..", and after a symlink it would not
            // mean what the path reads as.
            if path.split(separator: "/").contains("..") { skip(\.outsideFolder); continue }
            let file = messages.appendingPathComponent(path).resolvingSymlinksInPath()
            let type = file.pathExtension.lowercased()
            guard MessagesMediaScanner.mediaExtensions.contains(type) else { skip(\.otherType); continue }
            guard FileManager.default.fileExists(atPath: file.path) else { skip(\.noLocalFile); continue }
            guard WhatsAppDataFolder.isInside(file, folder) else { skip(\.outsideFolder); continue }
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  let bytes = values.fileSize, let modified = values.contentModificationDate else { skip(\.unreadable); continue }
            guard values.isRegularFile == true, bytes > 0 else { skip(\.noLocalFile); continue }

            let stamp = WhatsAppFileStamp(path: AccountLibrary.reference(for: path), bytes: bytes,
                                          modified: modified.timeIntervalSinceReferenceDate)
            let kind: WhatsAppMediaKind = Self.videoExtensions.contains(type) ? .video : .photo
            func count() {
                if kind == .video { chats[key]?.videos += 1 } else { chats[key]?.photos += 1 }
            }
            guard isWanted else {
                // Counted by file: nothing is opened. A hash already known is
                // carried, for when the chat is turned on again.
                if let remembered = known[stamp] { seen[stamp] = remembered }
                files.insert(file.path)
                if filesInChat[key, default: []].insert(file.path).inserted { count() }
                continue
            }
            let digest: String
            if let remembered = seen[stamp] ?? known[stamp] {
                digest = remembered
                seen[stamp] = digest
            } else if let computed = MessagesMediaScanner.contentHash(of: file) {
                digest = computed
                seen[stamp] = digest
                hashed += 1
                let time = now()
                if time - saved >= checkpointSeconds {
                    saved = time
                    checkpoint?(seen)
                }
            } else {
                openFailures += 1
                skip(\.unreadable)
                continue
            }
            files.insert(file.path)

            let id = "whatsapp:\(digest)"
            // ZMESSAGEDATE counts from Core Data's reference date, 2001.
            let date = row.date.map { Date(timeIntervalSinceReferenceDate: $0) }
            if var item = items[id] {
                item.chatKeys.insert(key)
                if let date, item.date.map({ date < $0 }) ?? true { item.date = date }
                items[id] = item
            } else {
                items[id] = WhatsAppMediaItem(id: id, url: file, kind: kind, date: date, modified: modified,
                                              bytes: Int64(bytes), chatKeys: [key])
                itemOrder.append(id)
            }
            if seenInChat[key, default: []].insert(id).inserted { count() }
        }

        let titles = WhatsAppAlbumTitle.titles(for: chats.filter { !$0.value.isLeftOut }.mapValues(\.name))
        for (key, title) in titles { chats[key]?.albumTitle = title }
        return WhatsAppScanReport(chats: chatOrder.compactMap { chats[$0] }, items: itemOrder.compactMap { items[$0] },
                                  skipped: total, known: seen, hashed: hashed, files: files.count, openFailures: openFailures,
                                  covered: opened.subtracting(passedBy))
    }

    /// Copies the database with its sidecars into a private folder, reads the
    /// media rows from the copy and removes it. The copy holds every message,
    /// so it is gone before the first file is hashed.
    private func rows(in folder: URL) throws -> [Row] {
        let files = FileManager.default
        let name = Self.snapshotPrefix + UUID().uuidString
        let snapshot = temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        Self.inUse.add(name)
        defer { Self.inUse.remove(name) }
        do { try files.createDirectory(at: snapshot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { throw WhatsAppReadError.snapshotFailed }
        defer { try? files.removeItem(at: snapshot) }

        let database = snapshot.appendingPathComponent(WhatsAppDataFolder.databaseName)
        let sources = ["", "-wal", "-shm"].map {
            (suffix: $0, url: folder.appendingPathComponent(WhatsAppDataFolder.databaseName + $0).resolvingSymlinksInPath())
        }
        do {
            // The shared memory file is rebuilt by readers, so it says nothing
            // about whether the database moved.
            try Self.copyUnchanged(sources.filter { $0.suffix != "-shm" }.map(\.url)) {
                for (suffix, source) in sources {
                    let copy = URL(fileURLWithPath: database.path + suffix)
                    try? files.removeItem(at: copy)
                    // A sidecar that links elsewhere is left behind, as is one
                    // that does not exist.
                    guard suffix.isEmpty || (files.fileExists(atPath: source.path) && WhatsAppDataFolder.isInside(source, folder)) else { continue }
                    try copyFile(source, copy)
                    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
                }
            }
            // A database in WAL mode with no -wal, as after a clean close, does
            // not open read-only until there is one, even an empty one
            // (measured with the system SQLite, macOS 27, 2026-12-29).
            if !files.fileExists(atPath: database.path + "-wal") {
                try Data().write(to: URL(fileURLWithPath: database.path + "-wal"))
            }
        } catch { throw WhatsAppReadError.snapshotFailed }

        var rows: [Row] = []
        do {
            let connection = try SQLiteDatabase(readOnly: database)
            try connection.query("""
            SELECT s.Z_PK, s.ZCONTACTJID, s.ZPARTNERNAME, m.ZMESSAGETYPE, m.ZMESSAGEDATE, i.ZMEDIALOCALPATH,
                s.ZARCHIVED, s.ZHIDDEN, s.ZREMOVED
            FROM ZWAMEDIAITEM i
            JOIN ZWAMESSAGE m ON i.ZMESSAGE = m.Z_PK
            JOIN ZWACHATSESSION s ON m.ZCHATSESSION = s.Z_PK
            ORDER BY i.Z_PK
            """) { row in
                rows.append(Row(session: row.int(0), address: row.string(1), name: row.string(2), type: row.int(3),
                                date: row.optionalDouble(4), path: row.string(5), isArchived: row.int(6) != 0,
                                isHidden: row.int(7) != 0, isRemoved: row.int(8) != 0))
            }
        } catch { throw WhatsAppReadError.databaseUnreadable }
        return rows
    }
}
