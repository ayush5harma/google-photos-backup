import Foundation
import PhotosBackupCore

/// One prepared export: part of a batch, or all of it.
@MainActor
final class StagedChunk {
    let id: Int
    let batch: SharedPass.Batch
    let staged: StagedBatch
    let accounts: Set<String>

    init(id: Int, batch: SharedPass.Batch, staged: StagedBatch, accounts: Set<String>) {
        self.id = id
        self.batch = batch
        self.staged = staged
        self.accounts = accounts
    }
}

/// A pass's prepared files on their way from the preparer to each account's
/// uploads. Core's StagedWindow says what may be held; this deletes the files
/// as soon as no account wants them, and all of them in `clear`.
@MainActor
final class StagedFeed {
    private(set) var window = StagedWindow()
    private(set) var chunks: [StagedChunk] = []
    /// The accounts still taking batches.
    private(set) var accounts: Set<String>
    /// Nothing more will be published.
    var closed = false
    /// Counts the times staged files were deleted.
    private(set) var freed = 0

    init(accounts: Set<String>) {
        self.accounts = accounts
    }

    func publish(_ batch: SharedPass.Batch, staged: StagedBatch, for wanted: Set<String>) {
        let chunk = StagedChunk(id: chunks.count, batch: batch, staged: staged, accounts: wanted.intersection(accounts))
        chunks.append(chunk)
        if !window.add(chunk.id, bytes: staged.bytes, accounts: chunk.accounts) { staged.remove() }
    }

    func started(_ chunk: StagedChunk) { window.started(chunk.id) }

    /// True when this was the last account to need it.
    @discardableResult
    func finished(_ chunk: StagedChunk, by account: String) -> Bool {
        guard window.finished(chunk.id, by: account) else { return false }
        chunk.staged.remove()
        freed += 1
        return true
    }

    func drop(_ account: String) {
        accounts.remove(account)
        for id in window.drop(account) {
            chunks[id].staged.remove()
            freed += 1
        }
    }

    func clear() {
        closed = true
        for id in window.clear() { chunks[id].staged.remove() }
    }
}

/// Opens once; everyone waiting, and everyone after, goes on.
@MainActor
final class Latch {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }
}

/// One at a time, in the order asked: an account's album steps, which would
/// otherwise make the same new album twice when two batches overlap.
@MainActor
final class Turn {
    private var taken = false
    private var queued: [CheckedContinuation<Void, Never>] = []

    func take() async {
        guard taken else {
            taken = true
            return
        }
        await withCheckedContinuation { queued.append($0) }
    }

    func give() {
        if queued.isEmpty {
            taken = false
        } else {
            queued.removeFirst().resume()
        }
    }
}

/// The items one send got a media key for.
@MainActor
final class Committed {
    var ids: [String] = []
}
