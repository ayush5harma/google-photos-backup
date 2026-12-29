import Foundation
import Testing
@testable import PhotosBackupCore

/// Originals exported a few at a time, each hashed as soon as it is written,
/// and handed over in the order asked for. Gates, not sleeps, set the order.
@Suite(.timeLimit(.minutes(1))) struct ExportQueueTests {
    private actor Log {
        private(set) var events: [String] = []
        private(set) var mostAtOnce = 0
        private var going = 0
        private var open: Set<Int> = []

        func begin(_ item: Int) {
            events.append("export \(item)")
            going += 1
            mostAtOnce = max(mostAtOnce, going)
        }

        func note(_ event: String) { events.append(event) }
        func done() { going -= 1 }
        func release(_ item: Int) { open.insert(item) }
        func isOpen(_ item: Int) -> Bool { open.contains(item) }
    }

    private static func wait(for item: Int, in log: Log) async {
        for _ in 0..<1000 where await !log.isOpen(item) { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func eachFileIsHashedBeforeItsSlotTakesTheNext() async {
        let log = Log()
        var delivered: [Int] = []
        let started = await ExportQueue.run([1, 2, 3], width: 1, mayStart: { _, _ in true }, export: { _, item in
            await log.begin(item)
            await log.done()
            return item
        }, hash: { item in
            await log.note("hash \(item)")
            return item * 10
        }, deliver: { _, hashed in delivered.append(hashed) })
        #expect(started == 3)
        #expect(await log.events == ["export 1", "hash 1", "export 2", "hash 2", "export 3", "hash 3"])
        #expect(delivered == [10, 20, 30])
    }

    @Test func noMoreThanTheWidthExportAtOnceAndTheOrderIsKept() async {
        let log = Log()
        var delivered: [Int] = []
        // The later an item, the sooner it is let go.
        let release = Task {
            for item in [2, 1, 0, 5, 4, 3] {
                await log.release(item)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        await ExportQueue.run(Array(0..<6), width: 3, mayStart: { _, _ in true }, export: { _, item in
            await log.begin(item)
            await Self.wait(for: item, in: log)
            await log.done()
            return item
        }, hash: { $0 }, deliver: { _, item in delivered.append(item) })
        await release.value
        #expect(await log.mostAtOnce == 3)
        #expect(delivered == Array(0..<6))
    }

    @Test func theFirstRefusalEndsTheCallAndSaysHowManyWereTaken() async {
        var delivered: [Int] = []
        var asked: [Int] = []
        let started = await ExportQueue.run(Array(0..<10), width: 3, mayStart: { index, _ in
            asked.append(index)
            return index < 4
        }, export: { _, item in item }, hash: { $0 }, deliver: { _, item in delivered.append(item) })
        #expect(started == 4)
        #expect(delivered == [0, 1, 2, 3])
        #expect(asked == [0, 1, 2, 3, 4])
    }
}
