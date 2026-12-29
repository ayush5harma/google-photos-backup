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

        public init(archived: Int = 0, failed: Int = 0, unarchivable: Int = 0) {
            self.archived = archived
            self.failed = failed
            self.unarchivable = unarchivable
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

    /// What an account has left to archive, chat by chat: each item Google
    /// confirmed in every chat album of `albums` that holds it, not archived
    /// yet, and new to the account when the chat sent it. What Google already
    /// had stays as it was there, and so does anything that is also a Photos
    /// item, by its bytes or by its media key.
    public static func due(albums: [AlbumSnapshot], state: BackupState) -> [[String]] {
        let others = state.uploaded.filter { !WhatsAppBackup.isItem($0.key) }.map(\.value)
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
                      !photoKeys.contains(record.mediaKey), record.sha1.map({ !photoBytes.contains($0) }) ?? true,
                      !unfiled.contains(id) else { return false }
                return listed.insert(id).inserted
            }
            return ids.isEmpty ? nil : ids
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
    ///   - on: keys of the chats that are on.
    ///   - photos: SHA-1s of the Photos items this run had in hand.
    @MainActor
    public static func run(accounts: [String], on: Set<String>, source: WhatsAppSource, photos: Set<Data>,
                           host: WhatsAppArchiveHost) async -> Outcome {
        var outcome = Outcome()
        // A chat whose files are all gone has no album from the read; what
        // was filed there is still due.
        var albums = source.albums(on: on)
        let read = Set(albums.map(\.id))
        for chat in source.chats where on.contains(chat.key) && !read.contains(WhatsAppBackup.albumID(for: chat.key)) {
            albums.append(AlbumSnapshot(id: WhatsAppBackup.albumID(for: chat.key), title: chat.albumTitle, kind: .user, assetIDs: []))
        }
        let wholeRead = source.isComplete && source.covers(on)
        var stopped: Bool { host.isHalting() || !host.isOn() || Task.isCancelled }
        for account in accounts {
            let chats = due(albums: albums, state: host.record(account))
            guard !chats.isEmpty, !stopped else { continue }
            var left = chats.reduce(0) { $0 + $1.count }
            attempt: for chat in chats {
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
                    var hashed: [(id: String, sha1: Data)] = []
                    var found: [String: Data] = [:], gone: [String] = []
                    for id in batch {
                        if stopped { break }
                        if let sha1 = record.uploaded[id]?.sha1 {
                            hashed.append((id, sha1))
                            continue
                        }
                        switch await verify(source.item(id), wholeRead: wholeRead) {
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
                    guard !sent.isEmpty else { continue }
                    let ids = sent.map(\.id)
                    do {
                        try await host.archive(account, sent.map { dedupKey(sha1: $0.sha1) })
                        outcome.archived += ids.count
                        host.keep(account) { $0.markArchived(ids) }
                    } catch {
                        outcome.failed += ids.count
                        switch error {
                        case .http, .invalidResponse:
                            continue
                        case .auth, .invalidCredential, .storageFull, .rateLimited, .network:
                            outcome.failed += left
                            break attempt
                        }
                    }
                }
            }
        }
        return outcome
    }

    private enum Verified: Sendable {
        case read(Data)
        /// Deleted from WhatsApp, or other bytes now.
        case gone
        case unreadable
    }

    private static func verify(_ item: WhatsAppMediaItem?, wholeRead: Bool) async -> Verified {
        guard let item else { return wholeRead ? .gone : .unreadable }
        return await Task.detached(priority: .utility) { () -> Verified in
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
    public var record: @MainActor (String) -> BackupState
    /// Changes an account's record and saves it.
    public var keep: @MainActor (String, (inout BackupState) -> Void) -> Void
    public var archive: @MainActor (String, [String]) async throws(GooglePhotosError) -> Void

    public init(isOn: @escaping @MainActor () -> Bool, isHalting: @escaping @MainActor () -> Bool,
                isHeld: @escaping @MainActor (String) async -> Bool,
                record: @escaping @MainActor (String) -> BackupState,
                keep: @escaping @MainActor (String, (inout BackupState) -> Void) -> Void,
                archive: @escaping @MainActor (String, [String]) async throws(GooglePhotosError) -> Void) {
        self.isOn = isOn
        self.isHalting = isHalting
        self.isHeld = isHeld
        self.record = record
        self.keep = keep
        self.archive = archive
    }
}
