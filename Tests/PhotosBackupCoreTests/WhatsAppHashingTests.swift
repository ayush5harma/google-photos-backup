import Foundation
import Testing
@testable import PhotosBackupCore

/// Only the chats that are on have their files opened, and what was hashed
/// survives a scan that was cut off.
@Suite struct WhatsAppHashingTests {
    private let first = "15550100@s.whatsapp.net"
    private let second = "15550101@s.whatsapp.net"
    private var firstKey: String { AccountLibrary.reference(for: first) }
    private var secondKey: String { AccountLibrary.reference(for: second) }

    private final class Box<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    @Test func aChatThatIsOffIsCountedByFileWithoutOpeningIt() throws {
        let fixture = try WhatsAppFixture()
        let on = try fixture.chat("Chat A", jid: first)
        let off = try fixture.chat("Chat B", jid: second)
        for (chat, path) in [(on, "Media/a/1.jpg"), (off, "Media/b/2.jpg"), (off, "Media/b/2.jpg"), (off, "Media/b/3.mp4")] {
            try fixture.media(chat: chat, path: path)
            try fixture.file(path, path)
        }
        // A file that cannot be opened still counts: nothing opens it.
        let locked = fixture.data.appendingPathComponent("Message/Media/b/2.jpg")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }

        let key = firstKey
        let report = try WhatsAppMediaReader(picked: fixture.data, temporaryDirectory: fixture.scratch,
                                             wants: { $0 == key }).scan()
        #expect(report.hashed == 1)
        #expect(report.items.map(\.chatKeys) == [[firstKey]])
        #expect(report.listedChats.map(\.key) == [secondKey, firstKey])
        #expect(report.listedChats.map(\.photos) == [1, 1])
        #expect(report.listedChats.map(\.videos) == [1, 0])
        #expect(report.files == 3)
        #expect(report.covered == [firstKey])
        #expect(WhatsAppFolderStatus(report: report) == .read(items: 3, chats: 2))
    }

    @Test func aHashAlreadyKnownIsKeptForAChatTurnedOff() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: first)
        try fixture.media(chat: chat, path: "Media/a/1.jpg")
        try fixture.file("Media/a/1.jpg", "one")
        let whole = try fixture.scan()
        let none = try WhatsAppMediaReader(picked: fixture.data, temporaryDirectory: fixture.scratch, known: whole.known,
                                           wants: { _ in false }).scan()
        #expect(none.items.isEmpty)
        #expect(none.known == whole.known)
    }

    @Test func theSourceSaysWhichChatsItCanSendWithoutAnotherRead() throws {
        let fixture = try WhatsAppFixture()
        for (jid, path) in [(first, "Media/a/1.jpg"), (second, "Media/b/2.jpg")] {
            try fixture.media(chat: try fixture.chat(nil, jid: jid), path: path)
            try fixture.file(path, path)
        }
        let key = firstKey
        let source = WhatsAppSource(report: try WhatsAppMediaReader(picked: fixture.data, temporaryDirectory: fixture.scratch,
                                                                    wants: { $0 == key }).scan())
        #expect(source.covers([firstKey]))
        #expect(!source.covers([firstKey, secondKey]))
        // A chat that is no longer there needs no read.
        #expect(source.covers([firstKey, "gone"]))
    }

    @Test func aChatNeverSeenIsReadWhenNewChatsAreIncluded() {
        var state = WhatsAppState()
        state.meet(["a"])
        state.set(["b"], on: true)
        #expect(!state.wants("a") && state.wants("b") && !state.wants("new"))
        state.includeNewChats = true
        #expect(!state.wants("a") && state.wants("new"))
    }

    /// The switches are asked before every file, not once a chat.
    @Test func aChatSwitchedOffPartWayHasNoMoreFilesOpenedAndIsNotCovered() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: first)
        for index in 1...3 {
            try fixture.media(chat: chat, path: "Media/a/\(index).jpg")
            try fixture.file("Media/a/\(index).jpg", "a\(index)")
        }
        let asked = Box(0)
        let report = try WhatsAppMediaReader(picked: fixture.data, temporaryDirectory: fixture.scratch,
                                             wants: { _ in
                                                 asked.value += 1
                                                 return asked.value == 1
                                             }).scan()

        #expect(report.hashed == 1 && report.items.count == 1)
        #expect(report.covered.isEmpty)
    }

    /// The main thread asks for a session before each read and forgets the
    /// folder: neither may wait for the reading thread's write.
    @Test func askingForASessionAndForgettingDoNotWaitForAWrite() throws {
        let fixture = try WhatsAppFixture()
        let url = fixture.root.appendingPathComponent("hashes.json")
        let writing = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let store = WhatsAppHashStore(url: url) { data, url in
            writing.signal()
            release.wait()
            try data.write(to: url)
        }
        let stamp = WhatsAppFileStamp(path: "a", bytes: 1, modified: 1)
        Thread.detachNewThread { store.merge([stamp: "hash"], session: 0) }
        writing.wait()

        let answered = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = store.session()
            store.remove()
            answered.signal()
        }
        #expect(answered.wait(timeout: .now() + 2) == .success)

        release.signal()
        store.settle()
        Thread.sleep(forTimeInterval: 0.2)
        // The write that was going does not bring the file back.
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(store.known().isEmpty)
    }

    @Test func hashesAreHandedOverAsTheScanGoesAndWhenItIsCutOff() async throws {
        let fixture = try WhatsAppFixture()
        let one = try fixture.chat("Chat A", jid: first)
        let two = try fixture.chat("Chat B", jid: second)
        for index in 1...5 {
            try fixture.media(chat: one, path: "Media/a/\(index).jpg")
            try fixture.file("Media/a/\(index).jpg", "a\(index)")
        }
        try fixture.media(chat: two, path: "Media/b/1.jpg")
        try fixture.file("Media/b/1.jpg", "b")
        try fixture.media(chat: two, path: "Media/b/2.jpg")
        try fixture.file("Media/b/2.jpg", "c")
        let picked = fixture.data, scratch = fixture.scratch, last = secondKey

        // By time, not by count: a save rewrites the whole file, so one every
        // fifty of twenty thousand files wrote 541 MB.
        let periodic = Box<[Int]>([])
        let clock = Box(0.0)
        _ = try WhatsAppMediaReader(picked: picked, temporaryDirectory: scratch,
                                    checkpoint: { periodic.value.append($0.count) },
                                    checkpointSeconds: 10, now: {
                                        clock.value += 4
                                        return clock.value
                                    }).scan()
        #expect(periodic.value == [3, 6])

        let cut = Box<[Int]>([])
        let stopped = await Task { () -> Bool in
            do {
                _ = try WhatsAppMediaReader(picked: picked, temporaryDirectory: scratch,
                                            wants: { key in
                                                if key == last { withUnsafeCurrentTask { $0?.cancel() } }
                                                return true
                                            },
                                            checkpoint: { cut.value.append($0.count) }).scan()
                return false
            } catch {
                return error is CancellationError
            }
        }.value
        #expect(stopped)
        #expect(cut.value == [6])
    }

    @Test func hashesLiveInTheirOwnFileAcrossLaunches() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: first)
        try fixture.media(chat: chat, path: "Media/a/1.jpg")
        try fixture.file("Media/a/1.jpg", "one")
        let report = try fixture.scan()
        let url = fixture.root.appendingPathComponent("state/whatsapp-hashes.json")

        let store = WhatsAppHashStore(url: url)
        #expect(store.known().isEmpty)
        store.merge(report.known, session: store.session())
        #expect(try fixture.scan(known: WhatsAppHashStore(url: url).known()).hashed == 0)
        // Hashed paths only.
        let text = try #require(String(data: Data(contentsOf: url), encoding: .utf8))
        #expect(!text.contains("Media") && !text.contains("15550100"))

        store.replace([:], session: store.session())
        #expect(WhatsAppHashStore(url: url).known().isEmpty)
        try Data("not json".utf8).write(to: url)
        #expect(WhatsAppHashStore(url: url).known().isEmpty)
    }

    @Test func aScanStillRunningDoesNotBringBackForgottenHashes() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: first)
        try fixture.media(chat: chat, path: "Media/a/1.jpg")
        try fixture.file("Media/a/1.jpg", "one")
        let report = try fixture.scan()
        let url = fixture.root.appendingPathComponent("whatsapp-hashes.json")

        let store = WhatsAppHashStore(url: url)
        let before = store.session()
        store.merge(report.known, session: before)
        store.remove()
        store.merge(report.known, session: before)
        store.replace(report.known, session: before)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(store.known().isEmpty)
    }
}
