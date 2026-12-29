import Foundation

/// The hashes of the files already read, in their own file: it is large, is
/// written from the reading thread as a scan goes, and no switch touches it.
/// Only a cache, so one that cannot be read is started again.
public final class WhatsAppHashStore: @unchecked Sendable {
    private let url: URL?
    private let lock = NSLock()
    private var hashes: [WhatsAppFileStamp: String]?
    private var generation = 0

    /// Without a URL nothing is read or written.
    public init(url: URL?) {
        self.url = url
    }

    /// What a scan passes with what it writes, so that one still running when
    /// the folder is forgotten brings nothing back.
    public func session() -> Int {
        lock.withLock { generation }
    }

    public func known() -> [WhatsAppFileStamp: String] {
        lock.withLock { loaded() }
    }

    /// Adds what a scan has hashed so far.
    public func merge(_ some: [WhatsAppFileStamp: String], session: Int) {
        lock.withLock {
            guard session == generation, !some.isEmpty else { return }
            save(loaded().merging(some) { _, new in new })
        }
    }

    /// A whole scan's hashes: files that are gone drop out.
    public func replace(_ all: [WhatsAppFileStamp: String], session: Int) {
        lock.withLock {
            guard session == generation, all != loaded() else { return }
            save(all)
        }
    }

    public func remove() {
        lock.withLock {
            generation += 1
            hashes = [:]
            if let url { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func loaded() -> [WhatsAppFileStamp: String] {
        if let hashes { return hashes }
        let read = url.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([WhatsAppFileStamp: String].self, from: $0) } ?? [:]
        hashes = read
        return read
    }

    private func save(_ new: [WhatsAppFileStamp: String]) {
        hashes = new
        guard let url else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(new).write(to: url, options: .atomic)
    }
}
