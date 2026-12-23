import Foundation
import Testing
@testable import PhotosBackupCore

@Suite struct ReplicateStoreTests {
    private func makeStore() throws -> (ReplicateStore, URL) {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("replicate-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return (ReplicateStore(supportDirectory: support), support)
    }

    private func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private static let ledger = #"{"v":1,"written_at":"2026-12-23T00:00:00Z","source_account":"0123456789abcdef","target_account":"fedcba9876543210","library":["d1","d2"],"albums":{"s1":{"target":"t1","title":"Summer in Jibhi","members":["d1"]},"s2":{"target":"t2","title":"Family","members":[]}}}"#

    private func object(_ url: URL) throws -> NSDictionary {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary)
    }

    @Test func removingAnAccountKeepsItsLedgersWithoutTitlesAndTouchesNoOthers() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        try store.prepare()
        let pairs = [("a", "b"), ("b", "a"), ("a", "c"), ("c", "a"), ("b", "c")]
        for (reference, target) in pairs { try Data(Self.ledger.utf8).write(to: store.ledgerURL(reference: reference, target: target)) }
        #expect(store.stripLedgers(of: "a", among: ["a", "b", "c"]) == ReplicateStore.LedgerStrip())

        let expected = try #require(try JSONSerialization.jsonObject(with: Data(Self.ledger
            .replacingOccurrences(of: #""title":"Summer in Jibhi","#, with: "")
            .replacingOccurrences(of: #""title":"Family","#, with: "").utf8)) as? NSDictionary)
        for (reference, target) in pairs.dropLast() {
            let url = store.ledgerURL(reference: reference, target: target)
            #expect(try object(url) == expected, "only the titles go")
            #expect(try mode(url) == 0o600)
        }
        #expect(try Data(contentsOf: store.ledgerURL(reference: "b", target: "c")) == Data(Self.ledger.utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).filter { $0.hasSuffix(".tmp") }.isEmpty)
    }

    @Test(arguments: ["not json Jibhi", #"{"v":1}"#, #"{"albums":[{"title":"Jibhi"}]}"#, #"{"albums":{"s1":"Jibhi"}}"#, #"["Jibhi"]"#])
    func aLedgerThatCannotBeReadIsDeleted(_ contents: String) throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        try store.prepare()
        let url = store.ledgerURL(reference: "a", target: "b")
        try Data(contents.utf8).write(to: url)
        #expect(store.stripLedgers(of: "a", among: ["b"]) == ReplicateStore.LedgerStrip(deleted: 1, stuck: 0))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aLedgerThatCannotBeRewrittenIsDeleted() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        try store.prepare()
        let url = store.ledgerURL(reference: "a", target: "b")
        try Data(Self.ledger.utf8).write(to: url)
        let result = store.stripLedgers(of: "a", among: ["b"]) { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        #expect(result == ReplicateStore.LedgerStrip(deleted: 1, stuck: 0))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aLedgerThatCanBeNeitherRewrittenNorDeletedIsReported() throws {
        let (store, support) = try makeStore()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.directory.path)
            try? FileManager.default.removeItem(at: support)
        }
        try store.prepare()
        try Data(Self.ledger.utf8).write(to: store.ledgerURL(reference: "a", target: "b"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path)
        #expect(store.stripLedgers(of: "a", among: ["b"]) == ReplicateStore.LedgerStrip(deleted: 0, stuck: 1))
    }

    @Test func aHalfWrittenLedgerBesideItGoesToo() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        try store.prepare()
        let url = store.ledgerURL(reference: "a", target: "b")
        // The bridge's temp name: the ledger's, a random part, ".tmp".
        let leftover = url.appendingPathExtension("k3j9xq.tmp")
        let other = store.ledgerURL(reference: "b", target: "c").appendingPathExtension("zz.tmp")
        for file in [leftover, other] { try Data(Self.ledger.utf8).write(to: file) }
        store.stripLedgers(of: "a", among: ["b", "c"])
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func livesInAFolderNamedReplicateUnderSupport() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        #expect(store.directory == support.appendingPathComponent("Replicate", isDirectory: true))
    }

    @Test func noFileNameHoldsAnAddress() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        let names = [store.snapshotURL(account: "jane@example.com"), store.planURL(target: "jane@example.com"),
                     store.ledgerURL(reference: "jane@example.com", target: "sam@example.com")].map(\.lastPathComponent)
        for name in names {
            #expect(!name.contains("jane") && !name.contains("sam") && !name.contains("@") && !name.contains("example"))
        }
        #expect(names[0].hasPrefix("snapshot-") && names[1].hasPrefix("plan-") && names[2].hasPrefix("ledger-"))
    }

    @Test func eachAccountAndEachPairHasAFileOfItsOwn() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        #expect(store.snapshotURL(account: "a") != store.snapshotURL(account: "b"))
        #expect(store.snapshotURL(account: "a") == store.snapshotURL(account: "a"))
        #expect(store.ledgerURL(reference: "a", target: "b") == store.ledgerURL(reference: "a", target: "b"))
        #expect(store.ledgerURL(reference: "a", target: "b") != store.ledgerURL(reference: "b", target: "a"))
        #expect(store.ledgerURL(reference: "a", target: "b") != store.ledgerURL(reference: "a", target: "c"))
    }

    // A ledger remembers the removals still pending for a pair; a name that changed between releases
    // would orphan it. The literals are sha256("reference\ntarget") cut to 16 hex digits.
    @Test func theLedgerNameOfAPairNeverChanges() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        #expect(store.ledgerURL(reference: "jane@example.com", target: "sam@example.com").lastPathComponent == "ledger-ab525801b9086a67.json")
        #expect(store.ledgerURL(reference: "sam@example.com", target: "jane@example.com").lastPathComponent == "ledger-c6e97cc280bcab26.json")
        // Another launch, another store object over the same folder: the same file.
        let again = ReplicateStore(supportDirectory: support)
        #expect(again.ledgerURL(reference: "jane@example.com", target: "sam@example.com") == store.ledgerURL(reference: "jane@example.com", target: "sam@example.com"))
    }

    @Test func foldersAreOwnerOnly() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        try store.prepare()
        #expect(try mode(store.directory) == 0o700)
        #expect(try mode(store.workDirectory) == 0o700)
    }

    @Test func anExistingLooseFolderIsTightened() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try store.prepare()
        #expect(try mode(store.directory) == 0o700)
    }

    @Test func hardenMakesFilesOwnerOnly() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        try store.prepare()
        let file = store.snapshotURL(account: "a")
        try Data("{}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        store.harden()
        #expect(try mode(file) == 0o600)
    }

    @Test func finishingARunRemovesSnapshotsPlansAndDownloadsButKeepsTheLedger() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        try store.prepare()
        let ledger = store.ledgerURL(reference: "a", target: "b")
        for url in [store.snapshotURL(account: "a"), store.snapshotURL(account: "b"), store.planURL(target: "b"), ledger,
                    store.workDirectory.appendingPathComponent("IMG_1.HEIC")] {
            try Data("x".utf8).write(to: url)
        }
        #expect(store.hasRunFiles)
        store.finishRun()
        #expect(!store.hasRunFiles)
        #expect(!FileManager.default.fileExists(atPath: store.snapshotURL(account: "a").path))
        #expect(!FileManager.default.fileExists(atPath: store.planURL(target: "b").path))
        #expect(!FileManager.default.fileExists(atPath: store.workDirectory.path))
        #expect(FileManager.default.fileExists(atPath: ledger.path))
    }

    @Test func finishingWithNoFolderIsHarmless() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        store.finishRun()
        #expect(!store.hasRunFiles)
    }
}
