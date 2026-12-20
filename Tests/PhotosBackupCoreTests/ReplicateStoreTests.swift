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

    @Test func removingAnAccountDeletesItsLedgersAsReferenceAndAsTargetAndNoOthers() throws {
        let (store, support) = try makeStore()
        defer { try? FileManager.default.removeItem(at: support) }
        try store.prepare()
        let pairs = [("a", "b"), ("b", "a"), ("a", "c"), ("c", "a"), ("b", "c")]
        for (reference, target) in pairs { try Data("{}".utf8).write(to: store.ledgerURL(reference: reference, target: target)) }
        store.removeLedgers(of: "a", among: ["a", "b", "c"])
        let alive = pairs.filter { FileManager.default.fileExists(atPath: store.ledgerURL(reference: $0.0, target: $0.1).path) }
        #expect(alive.map { "\($0.0)\($0.1)" } == ["bc"], "only the pair that does not involve the account stays")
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
