import Foundation

/// Reads the photos and videos of the Messages library by conversation: the
/// files of wanted conversations are hashed, the others are only counted.
/// The live database is only copied, and of a message only its date is
/// selected: never its text.
public struct MessagesChatReader: Sendable {
    public struct Configuration: Sendable {
        public var database: URL
        public var attachmentsRoot: URL
        public var homeDirectory: URL
        public var temporaryDirectory: URL
        public var names: HandleNames
        public var known: [WhatsAppFileStamp: String]

        public init(database: URL, attachmentsRoot: URL, homeDirectory: URL, temporaryDirectory: URL,
                    names: HandleNames = HandleNames(), known: [WhatsAppFileStamp: String] = [:]) {
            self.database = database
            self.attachmentsRoot = attachmentsRoot
            self.homeDirectory = homeDirectory
            self.temporaryDirectory = temporaryDirectory
            self.names = names
            self.known = known
        }

        /// The real library under a home folder.
        public static func standard(home: URL = UserHome.directory, names: HandleNames = HandleNames(),
                                    known: [WhatsAppFileStamp: String] = [:]) -> Configuration {
            Configuration(database: home.appendingPathComponent("Library/Messages/chat.db"),
                          attachmentsRoot: home.appendingPathComponent("Library/Messages/Attachments", isDirectory: true),
                          homeDirectory: home, temporaryDirectory: FileManager.default.temporaryDirectory,
                          names: names, known: known)
        }
    }

    private let configuration: Configuration
    private let wants: @Sendable (String) -> Bool
    private let checkpoint: (@Sendable ([WhatsAppFileStamp: String]) -> Void)?
    private let checkpointSeconds: TimeInterval
    private let now: @Sendable () -> TimeInterval

    /// `wants` is asked, by chat key, before each file: only a wanted chat's
    /// files are opened. `checkpoint` is handed the hashes about every
    /// `checkpointSeconds` of hashing and when the scan is cancelled.
    public init(configuration: Configuration, wants: @escaping @Sendable (String) -> Bool = { _ in false },
                checkpoint: (@Sendable ([WhatsAppFileStamp: String]) -> Void)? = nil, checkpointSeconds: TimeInterval = 10,
                now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.configuration = configuration
        self.wants = wants
        self.checkpoint = checkpoint
        self.checkpointSeconds = checkpointSeconds
        self.now = now
    }

    private struct Library {
        var rows: [ChatAttachmentRow]
        var handles: [Int64: String]
        var participants: [Int64: [Int64]]
    }

    /// Why a row's file is not used, or the file.
    private enum Found {
        case file(URL, type: String, bytes: Int, modified: Date)
        case skip(WritableKeyPath<MessagesChatSkips, Int>)
    }

    private static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]
    private static let groupStyle: Int64 = 43

    private static func key(_ row: ChatAttachmentRow) -> String {
        AccountLibrary.reference(for: row.identifier ?? "chat:\(row.chatRowID)")
    }

    /// Stops with CancellationError when the task it runs in is cancelled.
    public func scan() throws -> MessagesChatReport {
        try Task.checkCancellation()
        let library = try read()

        var chats: [String: MessagesChat] = [:]
        var names = Names()
        var seenInChat: [String: Set<String>] = [:]
        var items: [String: MessagesChatItem] = [:]
        var itemOrder: [String] = []
        var total = MessagesChatSkips()
        var skips: [String: MessagesChatSkips] = [:]
        var seen: [WhatsAppFileStamp: String] = [:]
        var hashed = 0
        var saved = now()
        var opened: Set<String> = []
        var passedBy: Set<String> = []

        for row in library.rows {
            if Task.isCancelled {
                checkpoint?(seen)
                throw CancellationError()
            }
            let key = Self.key(row)
            names.add(row, key: key, library: library)
            func skip(_ reason: WritableKeyPath<MessagesChatSkips, Int>) {
                total[keyPath: reason] += 1
                skips[key, default: MessagesChatSkips()][keyPath: reason] += 1
            }

            if row.isSticker { skip(\.sticker); continue }
            if row.isHidden { skip(\.hidden); continue }
            let path = row.filename.flatMap { $0.isEmpty ? nil : $0 }
            let type = ((path ?? row.transferName ?? "") as NSString).pathExtension.lowercased()
            guard MessagesMediaScanner.mediaExtensions.contains(type) else { skip(\.otherType); continue }

            // A photo or video row lists the conversation, file or no file.
            var chat = chats[key] ?? MessagesChat(key: key, name: nil, albumTitle: "", isGroup: false, photos: 0, videos: 0,
                                                  skipped: MessagesChatSkips(), latest: nil)
            if let date = AppleTime.date(row.lastDate), chat.latest.map({ date > $0 }) ?? true { chat.latest = date }
            chats[key] = chat

            // Asked for every file: a switch can be turned off mid-read.
            let isWanted = wants(key)
            if isWanted { opened.insert(key) } else { passedBy.insert(key) }
            guard let path else { skip(\.notOnThisMac); continue }
            let file: URL, fileType: String, bytes: Int, modified: Date
            switch find(path) {
            case let .skip(reason): skip(reason); continue
            case let .file(url, type, size, date): (file, fileType, bytes, modified) = (url, type, size, date)
            }

            let stamp = WhatsAppFileStamp(path: AccountLibrary.reference(for: path), bytes: bytes,
                                          modified: modified.timeIntervalSinceReferenceDate)
            let kind: MessagesChatItem.Kind = Self.videoExtensions.contains(fileType) ? .video : .photo
            func count(_ identity: String) {
                guard seenInChat[key, default: []].insert(identity).inserted else { return }
                if kind == .video { chats[key]?.videos += 1 } else { chats[key]?.photos += 1 }
            }
            guard isWanted else {
                // Counted by file: nothing is opened. A known hash is carried,
                // for when the chat is turned on again.
                if let remembered = configuration.known[stamp] { seen[stamp] = remembered }
                count(file.path)
                continue
            }
            let digest: String
            if let remembered = seen[stamp] ?? configuration.known[stamp] {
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
                skip(\.unreadable)
                continue
            }

            let id = MessagesChatBackup.itemPrefix + digest
            let date = AppleTime.date(row.firstDate)
            if var item = items[id] {
                item.chatKeys.insert(key)
                if let date, item.date.map({ date < $0 }) ?? true { item.date = date }
                items[id] = item
            } else {
                items[id] = MessagesChatItem(id: id, url: file, filename: "Messages-\(digest.prefix(12)).\(fileType)",
                                             kind: kind, date: date, modified: modified, bytes: Int64(bytes), chatKeys: [key])
                itemOrder.append(id)
            }
            count(id)
        }

        names.resolve(configuration.names)
        for key in chats.keys {
            chats[key]?.name = names.name(key)
            chats[key]?.isGroup = names.groups.contains(key)
            chats[key]?.skipped = skips[key] ?? MessagesChatSkips()
        }
        for (key, title) in MessagesChatAlbumTitle.titles(for: chats.mapValues(\.name)) { chats[key]?.albumTitle = title }
        let sorted = chats.values.sorted { a, b in
            let (x, y) = (a.latest ?? .distantPast, b.latest ?? .distantPast)
            return x != y ? x > y : a.key < b.key
        }
        return MessagesChatReport(chats: sorted, items: itemOrder.compactMap { items[$0] }, skipped: total, known: seen,
                                  hashed: hashed, covered: opened.subtracting(passedBy).intersection(chats.keys))
    }

    /// What names each conversation, gathered over all its chat rows.
    private struct Names {
        private var rows: Set<Int64> = []
        private var given: [String: String] = [:]
        private var identifiers: [String: String] = [:]
        private var people: [String: [String]] = [:]
        private var handles: [String: Set<String>] = [:]
        private var display: [String: String] = [:]
        var groups: Set<String> = []

        mutating func add(_ row: ChatAttachmentRow, key: String, library: Library) {
            guard rows.insert(row.chatRowID).inserted else { return }
            if row.style == MessagesChatReader.groupStyle { groups.insert(key) }
            if let name = row.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, given[key] == nil {
                given[key] = name
            }
            identifiers[key] = row.identifier ?? ""
            for handle in (library.participants[row.chatRowID] ?? []).compactMap({ library.handles[$0] })
            where handles[key, default: []].insert(handle).inserted {
                // An SMS and an iMessage row list the same person twice.
                people[key, default: []].append(handle)
            }
        }

        mutating func resolve(_ names: HandleNames) {
            for (key, identifier) in identifiers {
                let chat = ChatRow(rowID: 0, guid: "", identifier: identifier, displayName: given[key], service: nil, style: 0)
                display[key] = WhatsAppAlbumTitle.cleaned(
                    MessagesArchiver.title(chat: chat, people: (people[key] ?? []).map { names.display($0) }))
            }
        }

        func name(_ key: String) -> String? { display[key] }
    }

    /// The rows of a private copy of the database, which is gone before the
    /// first file is hashed: it holds every message.
    private func read() throws -> Library {
        MessagesSnapshot.sweep(in: configuration.temporaryDirectory)
        do {
            let snapshot = try MessagesSnapshot(of: configuration.database, in: configuration.temporaryDirectory)
            defer { snapshot.remove() }
            let database = try MessagesDatabase(snapshot: snapshot)
            return Library(rows: try database.chatAttachments(), handles: try database.handles(),
                           participants: try database.participants())
        } catch let error as MessagesArchiveError {
            switch error {
            case .needsFullDiskAccess: throw MessagesChatReadError.needsFullDiskAccess
            case .databaseMissing: throw MessagesChatReadError.databaseMissing
            case .unreadableDatabase: throw MessagesChatReadError.databaseUnreadable
            default: throw MessagesChatReadError.snapshotFailed
            }
        }
    }

    /// Finds a row's file without opening it.
    private func find(_ path: String) -> Found {
        if path.split(separator: "/").contains("..") { return .skip(\.outsideFolder) }
        let source = path.hasPrefix("~/")
            ? configuration.homeDirectory.appendingPathComponent(String(path.dropFirst(2)))
            : URL(fileURLWithPath: path)
        let file = source.resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.fileExists(atPath: file.path) else { return .skip(\.notOnThisMac) }
        guard WhatsAppDataFolder.isInside(file, configuration.attachmentsRoot) else { return .skip(\.outsideFolder) }
        // A link's target decides the type, as in MessagesMediaScanner.
        let type = file.pathExtension.lowercased()
        guard MessagesMediaScanner.mediaExtensions.contains(type) else { return .skip(\.otherType) }
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
                                                              .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              let modified = values.contentModificationDate else { return .skip(\.unreadable) }
        guard values.isRegularFile == true, let bytes = values.fileSize, bytes > 0,
              values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus == .current
        else { return .skip(\.notOnThisMac) }
        return .file(file, type: type, bytes: bytes, modified: modified)
    }
}
