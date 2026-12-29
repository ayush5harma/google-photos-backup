/// What a continued background task is told of a run, in thousandths of an
/// item. iOS ends a task whose progress stops moving, so it is nudged within
/// the units of the item in hand. A WhatsApp read still to come counts as one
/// item more, so there is room to move when every Photos item is done.
public struct ContinuedProgress: Equatable, Sendable {
    static let unitsPerItem: Int64 = 1000

    public private(set) var completed: Int64 = 0
    public private(set) var total: Int64 = 1

    public init() {}

    /// A nudge never reads as an item finished.
    public mutating func report(done: Int, total items: Int, reading: Bool, nudge: Bool) {
        let done = Int64(done), items = Int64(items) + (reading ? 1 : 0)
        let floor = done * Self.unitsPerItem
        let ceiling = max(floor, min((done + 1) * Self.unitsPerItem - 1, items * Self.unitsPerItem))
        completed = min(max(max(completed, floor) + (nudge ? 1 : 0), floor), ceiling)
        total = max(1, items * Self.unitsPerItem)
    }
}
