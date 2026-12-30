import CryptoKit
import Foundation

/// Chat items that are in their album leave Google Photos' main view.
public enum WhatsAppArchive {
    public struct Outcome: Equatable, Sendable {
        /// Items Google confirmed, and items left for the next run.
        public var archived = 0
        public var failed = 0
        /// Items newly found to have nothing to be archived by.
        public var unarchivable = 0
        /// Items Google refused to archive on their own.
        public var refused = 0

        public init(archived: Int = 0, failed: Int = 0, unarchivable: Int = 0, refused: Int = 0) {
            self.archived = archived
            self.failed = failed
            self.unarchivable = unarchivable
            self.refused = refused
        }
    }

    /// Google's dedup key for a file's bytes: the SHA-1 in URL-safe base64
    /// without padding (gpmc 0.9.0 utils.urlsafe_base64, its move_to_trash).
    public static func dedupKey(sha1: Data) -> String {
        sha1.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// A refused item is not asked for again every run, but is not written off:
    /// a refusal that was Google's fault would otherwise hide it for good.
    public static let refusedRetry: TimeInterval = 7 * 24 * 3600

    /// What an account has left to archive, chat by chat: each item Google
    /// confirmed in every chat album of `albums` that holds it, not archived
    /// yet, and new to the account when the chat sent it. What Google already
    /// had stays as it was there, and so does anything that is also a Photos
    /// item, by its bytes or by its media key.
    public static func due(albums: [AlbumSnapshot], state: BackupState, now: Date = Date()) -> [[String]] {
        dueByAlbum(albums, state: state, now: now).map(\.ids)
    }

    /// `due`, each list with the album it was found in.
    private static func dueByAlbum(_ albums: [AlbumSnapshot], state: BackupState,
                                   now: Date) -> [(album: String, ids: [String])] {
        let others = state.uploaded.filter { !ChatItems.isItem($0.key) }.map(\.value)
        let photoKeys = Set(others.map(\.mediaKey)), photoBytes = Set(others.compactMap(\.sha1))
        var unfiled: Set<String> = []
        for album in albums {
            // Only what Google confirmed: members held, skipped or taken as
            // known are not in the album.
            let mirror = state.mirrors[album.id]
            let filed = mirror?.googleAlbumID == nil ? [] : mirror?.addedAssetIDs ?? []
            unfiled.formUnion(album.assetIDs.filter { !filed.contains($0) })
        }
        var listed: Set<String> = []
        return albums.compactMap { album in
            // Also what was filed there and is no longer read, its file
            // deleted from WhatsApp since.
            let gone = (state.mirrors[album.id]?.addedAssetIDs ?? []).subtracting(album.assetIDs).sorted()
            let ids = (album.assetIDs + gone).filter { id in
                guard let record = state.uploaded[id], record.archived != true, record.unarchivable != true, !record.existing,
                      state.neverArchived?.contains(id) != true,
                      record.archiveRefused.map({ now.timeIntervalSince($0) >= refusedRetry }) ?? true,
                      !photoKeys.contains(record.mediaKey), record.sha1.map({ !photoBytes.contains($0) }) ?? true,
                      !unfiled.contains(id) else { return false }
                return listed.insert(id).inserted
            }
            return ids.isEmpty ? nil : (album.id, ids)
        }
    }

    /// Items in one call, and files read in one go for records that kept no
    /// SHA-1: what is read is saved after each, so a cut run reads it once.
    static let readBatchSize = 50

    /// The archive step of a run, account by account: what is due, one call a
    /// chat of at most 500 items, each recorded and saved once Google answers,
    /// so a run cut short keeps what it did. A record that kept its SHA-1
    /// needs no file. A refused call costs only its own items; a failure of
    /// the account or the network ends that account's attempt. Nothing is
    /// thrown: what is left is due again next run, and archiving twice changes
    /// nothing.
    /// - Parameters:
    ///   - now: what a refusal is dated by.
    ///   - photos: SHA-1s of the Photos items this run had in hand.
    @MainActor
    public static func run(accounts: [String], source: WhatsAppSource, photos: Set<Data>,
                           now: Date = Date(), host: WhatsAppArchiveHost) async -> Outcome {
        let on = host.chatsOn()
        // A chat whose files are all gone has no album from the read; what
        // was filed there is still due.
        var albums = source.albums(on: on)
        let read = Set(albums.map(\.id))
        for chat in source.chats where on.contains(chat.key) && !read.contains(WhatsAppBackup.albumID(for: chat.key)) {
            albums.append(AlbumSnapshot(id: WhatsAppBackup.albumID(for: chat.key), title: chat.albumTitle, kind: .user, assetIDs: []))
        }
        let wholeRead = source.isComplete && source.covers(on)
        let chats = ChatArchiveChats(albums: albums, chatKey: { WhatsAppBackup.chatKey(of: $0) },
                                     sha1: { await verify(source.item($0), wholeRead: wholeRead) })
        return await run(accounts: accounts, chats: chats, photos: photos, now: now, host: host)
    }

    /// The same step for the chats of any app: a WhatsApp folder on iOS, the
    /// conversations of Messages on the Mac (2026-12-31).
    @MainActor
    public static func run(accounts: [String], chats source: ChatArchiveChats, photos: Set<Data>,
                           now: Date = Date(), host: WhatsAppArchiveHost) async -> Outcome {
        var outcome = Outcome()
        let albums = source.albums
        var stopped: Bool { host.isHalting() || !host.isOn() || Task.isCancelled }
        for account in accounts {
            let chats = dueByAlbum(albums, state: host.record(account), now: now)
            guard !chats.isEmpty, !stopped else { continue }
            var left = chats.reduce(0) { $0 + $1.ids.count }
            // An item Google refused alone is marked only if it took another
            // call of this attempt, so a refusal of everything marks nothing.
            var accepted = false, refusedAlone: [String] = [], refusedInARow = 0
            attempt: for (album, chat) in chats {
                // Turned off since: nothing more is sent from it, and none of
                // its files is opened.
                let key = source.chatKey(album) ?? ""
                var chatOff: Bool { !host.chatsOn().contains(key) }
                let record = host.record(account)
                let kept = chat.filter { record.uploaded[$0]?.sha1 != nil }
                let older = chat.filter { record.uploaded[$0]?.sha1 == nil }
                for batch in kept.chunked(GooglePhotosClient.albumBatchSize) + older.chunked(readBatchSize) {
                    // A held step is left for the next run: waiting here
                    // would keep a finished backup from ending. Pause cancels
                    // nothing, so it is asked for, also after the answer about
                    // holds, which suspends.
                    if stopped { break attempt }
                    if await host.isHeld(account) || stopped { break attempt }
                    if chatOff {
                        left -= batch.count
                        continue
                    }
                    var hashed: [(id: String, sha1: Data)] = []
                    var found: [String: Data] = [:], gone: [String] = []
                    for id in batch {
                        if stopped || chatOff { break }
                        if let sha1 = record.uploaded[id]?.sha1 {
                            hashed.append((id, sha1))
                            continue
                        }
                        switch await source.sha1(id) {
                        case .read(let sha1):
                            found[id] = sha1
                            hashed.append((id, sha1))
                        case .gone: gone.append(id)
                        case .unreadable: outcome.failed += 1
                        }
                    }
                    if !found.isEmpty || !gone.isEmpty {
                        host.keep(account) { $0.noteArchiveHashes(found, gone: gone) }
                        outcome.unarchivable += gone.count
                    }
                    if stopped { break attempt }
                    left -= batch.count
                    let photoBytes = photos.union(host.record(account).photoHashes)
                    let sent = hashed.filter { !photoBytes.contains($0.sha1) }
                    guard !sent.isEmpty, !chatOff else { continue }
                    var call = Call(account: account, host: host, stopped: { stopped || chatOff })
                    await call.settle(sent.map { ($0.id, dedupKey(sha1: $0.sha1)) })
                    outcome.archived += call.archived.count
                    refusedAlone += call.refused
                    accepted = accepted || !call.archived.isEmpty
                    if stopped { break attempt }
                    if chatOff { continue }
                    outcome.failed += sent.count - call.archived.count - call.refused.count
                    refusedInARow = call.archived.isEmpty && !call.ended ? refusedInARow + 1 : 0
                    // Each wholly refused batch costs up to six calls.
                    if call.ended || refusedInARow == 2 {
                        outcome.failed += left
                        break attempt
                    }
                }
            }
            if accepted, !refusedAlone.isEmpty {
                host.keep(account) { $0.markArchiveRefused(refusedAlone, at: now) }
                outcome.refused += refusedAlone.count
            } else if !stopped {
                outcome.failed += refusedAlone.count
            }
        }
        return outcome
    }

    /// Whether Google said no to these keys, rather than the account, the
    /// network or a server in trouble: only then is a smaller call of use.
    private static func isRefusal(_ error: GooglePhotosError) -> Bool {
        if case let .http(status, _) = error { return (400..<500).contains(status) && status != 408 }
        return false
    }

    /// One batch against one account. A refused call is halved down to single
    /// items, as Bridge/replicate.py does, so one bad key does not keep its
    /// neighbours in the main view. When the batch, both halves and three
    /// single keys are all refused, the refusal is not about a key, and 500
    /// items do not cost a thousand calls. Three items or fewer are all asked
    /// for on their own.
    @MainActor
    private struct Call {
        let account: String
        let host: WhatsAppArchiveHost
        let stopped: @MainActor () -> Bool
        var archived: Set<String> = []
        /// Refused on their own, for the attempt to judge.
        var refused: [String] = []
        /// Stopped, held, or the account cannot be asked any more.
        var ended = false

        typealias Item = (id: String, key: String)

        private enum Answer { case done, refused, ended }

        private mutating func ask(_ items: [Item]) async -> Answer {
            if ended || stopped() { return end() }
            if await host.isHeld(account) || stopped() { return end() }
            do {
                try await host.archive(account, items.map(\.key))
            } catch {
                return WhatsAppArchive.isRefusal(error) ? .refused : end()
            }
            let ids = items.map(\.id)
            archived.formUnion(ids)
            host.keep(account) { $0.markArchived(ids) }
            return .done
        }

        private mutating func end() -> Answer {
            ended = true
            return .ended
        }

        mutating func settle(_ items: [Item]) async {
            guard await ask(items) == .refused else { return }
            if items.count == 1 { refused.append(items[0].id) } else { await halve(items, first: true) }
        }

        private mutating func halve(_ items: [Item], first: Bool) async {
            let half = items.count / 2
            let parts = [Array(items[..<half]), Array(items[half...])]
            var answers: [Answer] = []
            for part in parts { answers.append(await ask(part)) }
            if ended { return }
            // Of two items the halves were the single keys.
            if first, items.count > 2, answers.allSatisfy({ $0 == .refused }) {
                var one = false
                for item in [items[0], items[half], items[items.count - 1]] {
                    if await ask([item]) == .done { one = true; break }
                }
                if ended { return }
                if !one {
                    if items.count == 3 { refused += items.map(\.id) }
                    return
                }
                answers = []
                for part in parts { answers.append(await ask(part)) }
            }
            for (part, answer) in zip(parts, answers) where answer == .refused && !ended {
                if part.count == 1 { refused.append(part[0].id) } else { await halve(part, first: false) }
            }
        }
    }

    private static func verify(_ item: WhatsAppMediaItem?, wholeRead: Bool) async -> ChatArchiveRead {
        guard let item else { return wholeRead ? .gone : .unreadable }
        return await Task.detached(priority: .utility) { () -> ChatArchiveRead in
            switch item.verifiedSHA1() {
            case (.ready, let sha1?): .read(sha1)
            case (.gone, _), (.changed, _): .gone
            default: .unreadable
            }
        }.value
    }
}

extension WhatsAppMediaItem {
    /// `check()` and the SHA-1 Google dedupes by, from one read of the file.
    public func verifiedSHA1() -> (FileCheck, Data?) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (.gone, nil) }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return (.unreadable, nil) }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard hash == contentHash else { return (.changed, nil) }
        return (.ready, Data(Insecure.SHA1.hash(data: data)))
    }
}

/// What reading a chat item's file gave the archive step.
public enum ChatArchiveRead: Equatable, Sendable {
    /// The SHA-1 of the bytes that were uploaded.
    case read(Data)
    /// Deleted from the chat, or other bytes now: nothing to archive it by.
    case gone
    case unreadable
}

/// The chats the archive step works through, whatever app they are of.
@MainActor
public struct ChatArchiveChats {
    /// One album a chat that is on, also a chat nothing could be read of:
    /// what was filed in its album is still due.
    public var albums: [AlbumSnapshot]
    /// The chat an album is of, by the key `WhatsAppArchiveHost.chatsOn` uses.
    public var chatKey: @MainActor (String) -> String?
    /// The SHA-1 of an item whose record kept none, from its file.
    public var sha1: @MainActor (String) async -> ChatArchiveRead

    public init(albums: [AlbumSnapshot], chatKey: @escaping @MainActor (String) -> String?,
                sha1: @escaping @MainActor (String) async -> ChatArchiveRead) {
        self.albums = albums
        self.chatKey = chatKey
        self.sha1 = sha1
    }
}

/// What the archive step asks of the app. Each answer is read when it is
/// needed, so a switch turned off or a pause takes effect mid-step.
@MainActor
public struct WhatsAppArchiveHost {
    /// "Archive after adding to the album".
    public var isOn: @MainActor () -> Bool
    /// The run is pausing or stopping.
    public var isHalting: @MainActor () -> Bool
    /// A "When to back up" condition, or Google's hold on this account.
    public var isHeld: @MainActor (String) async -> Bool
    /// Keys of the chats that are on.
    public var chatsOn: @MainActor () -> Set<String>
    public var record: @MainActor (String) -> BackupState
    /// Changes an account's record and saves it.
    public var keep: @MainActor (String, (inout BackupState) -> Void) -> Void
    public var archive: @MainActor (String, [String]) async throws(GooglePhotosError) -> Void

    public init(isOn: @escaping @MainActor () -> Bool, isHalting: @escaping @MainActor () -> Bool,
                isHeld: @escaping @MainActor (String) async -> Bool,
                chatsOn: @escaping @MainActor () -> Set<String>,
                record: @escaping @MainActor (String) -> BackupState,
                keep: @escaping @MainActor (String, (inout BackupState) -> Void) -> Void,
                archive: @escaping @MainActor (String, [String]) async throws(GooglePhotosError) -> Void) {
        self.isOn = isOn
        self.isHalting = isHalting
        self.isHeld = isHeld
        self.chatsOn = chatsOn
        self.record = record
        self.keep = keep
        self.archive = archive
    }
}
