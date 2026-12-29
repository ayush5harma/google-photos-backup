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

/// One account with everything the model read uploaded and filed.
@MainActor
private final class Account {
    var state = BackupState()
    var calls = 0

    init(model: WhatsAppFolderModel) {
        for item in model.source.items { state.recordUpload(assetID: item.id, mediaKey: item.id, existing: false) }
        for album in model.source.albums(on: model.state.chatsOn) {
            state.recordAlbum(album.id, googleAlbumID: album.title, added: album.assetIDs, members: album.assetIDs)
        }
    }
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
    /// The app's archive step over a real folder model: its switch and chats
    /// are the model's own, with every item in its album. `during` runs inside
    /// each request; returns how many were made.
    private func archiveCalls(_ during: @escaping @MainActor (WhatsAppFolderModel) -> Void) async throws -> Int {
        let harness = try Harness()
        let model = harness.launch()
        await model.choose(harness.fixture.data).value
        model.set([harness.firstKey, harness.secondKey], on: true)
        await harness.until("both chats are read") { model.isReady && model.source.items.count == 2 }
        let account = Account(model: model)
        let host = WhatsAppArchiveHost(
            isOn: { model.archivesNow }, isHalting: { false }, isHeld: { _ in false },
            chatsOn: { model.state.chatsOn }, record: { _ in account.state },
            keep: { _, change in change(&account.state) },
            archive: { _, _ throws(GooglePhotosError) in
                account.calls += 1
                during(model)
            })
        _ = await WhatsAppArchive.run(accounts: ["p"], source: model.source, photos: [], host: host)
        return account.calls
    }

    @Test func forgetFolderEndsARunningArchiveStep() async throws {
        #expect(try await archiveCalls { $0.forget() } == 1)
    }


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
