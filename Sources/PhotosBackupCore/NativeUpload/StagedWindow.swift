import Foundation

/// What the iOS engine may hold on disk while it prepares batches ahead of
/// the uploads. Added 2026-12-29: until then a batch had to be exported and
/// hashed in full, one item at a time, and only batches under 300 MB had the
/// next one prepared beside them, so the link stood idle in between.
///
/// A batch is "ahead" until an account starts sending it, then "behind" once
/// one account is done with it and another is not. The batch going up is
/// neither, so a single large video never holds back the next one.
public struct StagedWindow: Equatable, Sendable {
    /// The Mac's StagingWindow keeps two batches ahead too.
    public static let batchesAhead = StagingWindow.batchesAhead
    /// Half the Mac's: a margin chosen for a phone, not a measured limit.
    public static let bytesAhead: Int64 = 1_000_000_000
    /// Kept for a slower account alone before the faster one waits for it.
    public static let bytesBehind: Int64 = 1_000_000_000
    public static let freeSpaceFloor = ReplicatePhoneLimits.freeSpaceFloor

    public enum Export: Equatable, Sendable {
        case go
        /// Hand over what the batch holds; the rest waits for room.
        case enough
        /// Nothing staged will free space: the run stops.
        case outOfSpace
    }

    private struct Staged: Equatable, Sendable {
        let bytes: Int64
        var waiting: Set<String>
        var started = false
        var finishedByOne = false
    }

    private var staged: [Int: Staged] = [:]

    public init() {}

    public var isEmpty: Bool { staged.isEmpty }

    /// False when no account wants it: it is not held, and its files can go.
    @discardableResult
    public mutating func add(_ id: Int, bytes: Int64, accounts: Set<String>) -> Bool {
        guard !accounts.isEmpty else { return false }
        staged[id] = Staged(bytes: bytes, waiting: accounts)
        return true
    }

    public mutating func started(_ id: Int) { staged[id]?.started = true }

    /// True once no account is left to send it: its files go.
    public mutating func finished(_ id: Int, by account: String) -> Bool {
        guard staged[id]?.waiting.remove(account) != nil else { return false }
        staged[id]?.finishedByOne = true
        guard staged[id]?.waiting.isEmpty == true else { return false }
        staged[id] = nil
        return true
    }

    /// An account that sends nothing more: the batches only it still needed.
    public mutating func drop(_ account: String) -> [Int] {
        var gone: [Int] = []
        for id in staged.keys.sorted() {
            staged[id]?.waiting.remove(account)
            if staged[id]?.waiting.isEmpty == true {
                staged[id] = nil
                gone.append(id)
            }
        }
        return gone
    }

    /// Stop: everything held, to be deleted.
    public mutating func clear() -> [Int] {
        defer { staged = [:] }
        return staged.keys.sorted()
    }

    private var ahead: [Staged] { staged.values.filter { !$0.started } }
    private var aheadBytes: Int64 { ahead.reduce(0) { $0 + $1.bytes } }
    private var behindBytes: Int64 { staged.values.filter(\.finishedByOne).reduce(0) { $0 + $1.bytes } }

    /// Whether another batch may be started.
    public func mayPrepare(freeSpace: Int64?) -> Bool {
        if let freeSpace, freeSpace < Self.freeSpaceFloor, !staged.isEmpty { return false }
        return StagingWindow.mayStage(batchesReady: ahead.count, bytesReady: aheadBytes, limit: Self.bytesAhead)
            && behindBytes < Self.bytesBehind
    }

    /// Whether the batch being built may start exporting one more item.
    /// - Parameters:
    ///   - building: bytes the batch already holds.
    ///   - inFlight: the likely bytes of the items still exporting.
    ///   - next: the item's likely size, or nil when Photos cannot say.
    public func mayExport(building: Int64, inFlight: Int64, next: Int64?, freeSpace: Int64?) -> Export {
        // Alone, an item is judged on the floor only, as it always was.
        let first = building == 0 && inFlight == 0
        if let freeSpace, freeSpace < Self.freeSpaceFloor { return first && staged.isEmpty ? .outOfSpace : .enough }
        if first {
            // Beside something still held, an item the disk cannot take now
            // would fail: it waits for those files to go.
            if !staged.isEmpty, let freeSpace, let next, freeSpace - next < Self.freeSpaceFloor { return .enough }
            return .go
        }
        let fits = StagingWindow.mayExportAhead(staged: aheadBytes + building + inFlight, next: next,
                                                freeSpace: freeSpace.map { $0 - inFlight },
                                                limit: Self.bytesAhead, floor: Self.freeSpaceFloor)
        return fits ? .go : .enough
    }
}
