import Foundation

/// The order originals are prepared in: `width` slots, each exporting one item
/// and hashing its file before it takes the next, so that hashing does not
/// wait for a whole batch. Items start in order and are handed over in order,
/// whichever finishes first.
public enum ExportQueue {
    /// - Parameters:
    ///   - mayStart: asked before each item; the first refusal ends the call.
    ///   - deliver: each started item's result, in the items' order.
    /// - Returns: how many items were started, all from the front.
    @discardableResult
    public static func run<Item: Sendable, File: Sendable, Hashed: Sendable>(
        _ items: [Item], width: Int, isolation: isolated (any Actor)? = #isolation,
        mayStart: (Int, Item) -> Bool,
        export: @escaping @Sendable (Int, Item) async -> File,
        hash: @escaping @Sendable (File) async -> Hashed,
        deliver: (Item, Hashed) -> Void) async -> Int {
        await withTaskGroup(of: (Int, Hashed).self, returning: Int.self, isolation: isolation) { group in
            var started = 0
            var going = 0
            var delivered = 0
            var waiting: [Int: Hashed] = [:]
            var refused = false
            func fill() {
                while !refused, going < max(1, width), started < items.count {
                    let index = started
                    let item = items[index]
                    guard mayStart(index, item) else {
                        refused = true
                        return
                    }
                    started += 1
                    going += 1
                    group.addTask { (index, await hash(await export(index, item))) }
                }
            }
            fill()
            while let (index, result) = await group.next() {
                going -= 1
                waiting[index] = result
                while let next = waiting.removeValue(forKey: delivered) {
                    deliver(items[delivered], next)
                    delivered += 1
                }
                fill()
            }
            return started
        }
    }
}
