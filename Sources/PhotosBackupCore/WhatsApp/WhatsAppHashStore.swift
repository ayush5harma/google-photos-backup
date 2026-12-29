import Foundation

/// The hashes of the files already read, in their own file: it is large, is
/// written from the reading thread as a scan goes, and no switch touches it.
/// Only a cache, so one that cannot be read is started again.
public final class WhatsAppHashStore: @unchecked Sendable {
    private let url: URL?
    /// Guards what is in memory, and is never held over file work: the main
    /// thread takes it to start a read and to forget the folder.
    private let lock = NSLock()
    /// Every read, write and removal of the file, one at a time and in order.
    private let files = DispatchQueue(label: "photos-backup.whatsapp-hashes")
    private var hashes: [WhatsAppFileStamp: String]?
    private var generation = 0
    private let write: @Sendable (Data, URL) throws -> Void

    /// Without a URL nothing is read or written.
    public convenience init(url: URL?) {
        self.init(url: url) { try $0.write(to: $1, options: .atomic) }
    }

    init(url: URL?, write: @escaping @Sendable (Data, URL) throws -> Void) {
        self.url = url
        self.write = write
    }

    /// What a scan passes with what it writes, so that one still running when
    /// the folder is forgotten brings nothing back.
    public func session() -> Int {
        lock.withLock { generation }
    }

    public func known() -> [WhatsAppFileStamp: String] {
        files.sync { loaded() }
    }

    /// Adds what a scan has hashed so far.
    public func merge(_ some: [WhatsAppFileStamp: String], session: Int) {
        files.sync {
            guard session == self.session(), !some.isEmpty else { return }
            save(loaded().merging(some) { _, new in new }, session: session)
        }
    }

    /// A whole scan's hashes: files that are gone drop out.
    public func replace(_ all: [WhatsAppFileStamp: String], session: Int) {
        files.sync {
            guard session == self.session(), all != loaded() else { return }
            save(all, session: session)
        }
    }

    /// Returns at once. The removal is queued behind a write going now, which
    /// therefore cannot bring the file back.
    public func remove() {
        lock.withLock {
            generation += 1
            hashes = [:]
        }
        files.async { [url] in
            if let url { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Waits for the file work asked for so far.
    func settle() {
        files.sync {}
    }

    private func loaded() -> [WhatsAppFileStamp: String] {
        if let hashes = lock.withLock({ hashes }) { return hashes }
        let read = url.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([WhatsAppFileStamp: String].self, from: $0) } ?? [:]
        return lock.withLock {
            // Removed while it was being read.
            if hashes == nil { hashes = read }
            return hashes ?? [:]
        }
    }

    private func save(_ new: [WhatsAppFileStamp: String], session: Int) {
        let current = lock.withLock {
            guard session == generation else { return false }
            hashes = new
            return true
        }
        guard current, let url else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(new) { try? write(data, url) }
    }
}
