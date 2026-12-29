import Foundation
import Testing
@testable import PhotosBackupCore

/// Holds a read, on its own thread, until the test opens it.
private final class Gate: @unchecked Sendable {
    private let condition = NSCondition()
    private var closed = false
    private var held = false

    var isHolding: Bool { condition.withLock { held } }

    func close() { condition.withLock { closed = true; held = false } }

    func open() {
        condition.withLock {
            closed = false
            condition.broadcast()
        }
    }

    func pass() {
        condition.lock()
        defer { condition.unlock() }
        while closed {
            held = true
            condition.wait()
        }
    }
}

private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

/// The folder model over a made-up folder, with a bookmark that is the path.
@MainActor
private final class Harness {
    let fixture: WhatsAppFixture
    let gate = Gate()
    private let suite = "wa-model-\(UUID().uuidString)"
    var support: URL { fixture.root.appendingPathComponent("support", isDirectory: true) }

    let first = "911111111111@s.whatsapp.net"
    let second = "922222222222@s.whatsapp.net"
    var firstKey: String { AccountLibrary.reference(for: first) }
    var secondKey: String { AccountLibrary.reference(for: second) }

    init() throws {
        fixture = try WhatsAppFixture()
        for (name, jid, folder) in [("Chat A", first, "a"), ("Chat B", second, "b")] {
            let chat = try fixture.chat(name, jid: jid)
            try fixture.media(chat: chat, path: "Media/\(folder)/1.jpg")
            try fixture.file("Media/\(folder)/1.jpg", folder)
        }
    }

    deinit {
        gate.open()
        UserDefaults().removePersistentDomain(forName: suite)
    }

    /// A launch of the app: what an earlier one saved is there.
    func launch() -> WhatsAppFolderModel {
        let bookmark = WhatsAppFolderBookmark(defaults: UserDefaults(suiteName: suite)!,
                                              make: { Data($0.path.utf8) },
                                              open: { (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self), isDirectory: true), false) })
        return WhatsAppFolderModel(bookmark: bookmark, directory: support, temporaryDirectory: fixture.scratch)
    }

    func until(_ what: Comment, _ condition: () -> Bool) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("never happened: \(what)")
    }
}

@MainActor
@Suite(.serialized) struct WhatsAppFolderModelTests {
    /// A refresh task launching the app gives a read ten seconds.
    @Test func aReadCutOffBeforeAnyGoodOneIsMadeAgainWhenTheAppIsOpened() async throws {
        let harness = try Harness()
        let picking = harness.launch()
        picking.includeNewChats(true)
        await picking.choose(harness.fixture.data).value

        let model = harness.launch()
        let gate = harness.gate
        gate.close()
        model.willScan = { gate.pass() }
        let run = Task { await model.prepareForRun(background: true) }
        await harness.until("the run reads") { model.status == .reading }
        run.cancel()
        #expect(await run.value == false)
        gate.open()

        model.restore()
        await harness.until("opening the app reads again") { model.chats.count == 2 }
        #expect(model.status != nil)
    }

    @Test func aReadCutOffAfterAGoodOneKeepsItsStatusLine() async throws {
        let harness = try Harness()
        let model = harness.launch()
        model.includeNewChats(true)
        await model.choose(harness.fixture.data).value
        let good = model.status
        model.wait()

        let gate = harness.gate
        gate.close()
        model.willScan = { gate.pass() }
        let run = Task { await model.prepareForRun(background: true) }
        await harness.until("the run reads") { model.status == .reading }
        run.cancel()
        _ = await run.value
        #expect(model.status == good)
    }

    /// A read can stay in the system after it is called off (a permission
    /// question nobody answers): no run starts a second one beside it, or
    /// waits for it again.
    @Test func aReadARunGaveUpOnIsNotStartedAgainWhileItIsOut() async throws {
        let harness = try Harness()
        let picking = harness.launch()
        picking.includeNewChats(true)
        await picking.choose(harness.fixture.data).value

        let model = harness.launch()
        let gate = harness.gate
        let reads = Count()
        gate.close()
        model.willScan = { reads.add(); gate.pass() }
        let run = Task { await model.prepareForRun(background: false) }
        await harness.until("the run reads") { gate.isHolding }
        model.giveUp()
        run.cancel()
        #expect(await run.value == false)
        #expect(model.isOverdue)

        #expect(await model.prepareForRun(background: false) == false)
        model.restore()
        model.set([harness.firstKey], on: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(reads.value == 1)

        gate.open()
        await harness.until("the read comes back") { !model.isOverdue }
        #expect(await model.prepareForRun(background: false))
        #expect(reads.value == 2)
    }

    /// Stop or Pause calls a read off; it may not have returned by the next run.
    @Test func aCalledOffReadThatIsStillOutIsWaitedForNotDoubled() async throws {
        let harness = try Harness()
        let picking = harness.launch()
        picking.includeNewChats(true)
        await picking.choose(harness.fixture.data).value

        let model = harness.launch()
        let gate = harness.gate
        let reads = Count()
        gate.close()
        model.willScan = { reads.add(); gate.pass() }
        let stopped = Task { await model.prepareForRun(background: false) }
        await harness.until("the run reads") { gate.isHolding }
        stopped.cancel()
        _ = await stopped.value

        let next = Task { await model.prepareForRun(background: false) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(reads.value == 1)
        gate.open()
        #expect(await next.value)
        #expect(reads.value == 2)
    }

    /// A refresh task can read the folder and then start no run, its backlog
    /// being too large for half a minute.
    @Test func whatWasLeftIsOwedUntilARunTakesIt() async throws {
        let harness = try Harness()
        let model = harness.launch()
        model.includeNewChats(true)
        await model.choose(harness.fixture.data).value
        model.wait()

        #expect(await model.prepareForRun(background: false))
        #expect(model.state.owed == true)
        model.taken()
        #expect(model.state.owed == nil)
    }

    @Test func aChatTurnedOffWhileItsFolderIsReadIsNotOpened() async throws {
        let harness = try Harness()
        let model = harness.launch()
        await model.choose(harness.fixture.data).value

        let gate = harness.gate
        gate.close()
        model.willScan = { gate.pass() }
        model.set([harness.firstKey, harness.secondKey], on: true)
        await harness.until("the switches start a read") { gate.isHolding }
        model.turnAllOff()
        gate.open()
        await harness.until("the read ends") { model.status != .reading }

        #expect(model.source.items.isEmpty)
        let hashes = harness.support.appendingPathComponent("whatsapp-hashes.json")
        #expect(WhatsAppHashStore(url: hashes).known().isEmpty)
    }

    @Test func aChatTurnedOnWhileTheFolderIsReadIsReadAfterwards() async throws {
        let harness = try Harness()
        let model = harness.launch()
        await model.choose(harness.fixture.data).value

        let gate = harness.gate
        gate.close()
        model.didScan = { gate.pass() }
        model.set([harness.firstKey], on: true)
        await harness.until("the first read is done, its result not yet used") { gate.isHolding }
        model.set([harness.secondKey], on: true)
        gate.open()

        await harness.until("both chats are read") { model.isReady }
        #expect(model.albums.count == 2)
    }
}
