import CryptoKit
import Foundation

/// `Application Support/<bundle id>/Replicate/`: the files a Replicate run
/// leaves on disk. Snapshots hold every file name and album title of an
/// account and plans hold names too, so the folder is 0700 and each file 0600,
/// snapshots and plans are deleted when a run ends, and no file is named
/// after an address (a hash of the account ids stands for them). Only the
/// ledger of the last completed run per reference and target pair stays: it
/// is what lets the next run tell "the reference dropped this" from "the
/// target has something extra".
public struct ReplicateStore: Sendable {
    public static let folderName = "Replicate"

    public let directory: URL

    public init(supportDirectory: URL) {
        directory = supportDirectory.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    /// Where the bridge puts the files it downloads before an upload.
    public var workDirectory: URL { directory.appendingPathComponent("work", isDirectory: true) }

    public func snapshotURL(account id: String) -> URL {
        directory.appendingPathComponent("snapshot-\(AccountLibrary.reference(for: id)).json")
    }

    public func planURL(target id: String) -> URL {
        directory.appendingPathComponent("plan-\(AccountLibrary.reference(for: id)).json")
    }

    /// One per reference and target pair: reversing them is another ledger.
    public func ledgerURL(reference: String, target: String) -> URL {
        let digest = SHA256.hash(data: Data("\(reference)\n\(target)".utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined().prefix(16)
        return directory.appendingPathComponent("ledger-\(name).json")
    }

    /// An account was removed: the ledgers it shared with each other account,
    /// as reference and as target. A ledger is named by a hash of the pair, so
    /// the pairs are enumerated rather than found by name.
    public func removeLedgers(of account: String, among others: [String]) {
        let files = FileManager.default
        for other in others where other != account {
            for url in [ledgerURL(reference: account, target: other), ledgerURL(reference: other, target: account)] {
                try? files.removeItem(at: url)
            }
        }
    }

    /// Creates the folder and the work folder, both 0700.
    public func prepare() throws {
        let files = FileManager.default
        for folder in [directory, workDirectory] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // A folder that already existed keeps its mode through createDirectory.
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
    }

    /// Every file in the folder 0600, whoever wrote it. The bridge writes
    /// its own files 0600; this is the app's guarantee, not its trust.
    public func harden() {
        let files = FileManager.default
        let names = (try? files.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names {
            let url = directory.appendingPathComponent(name)
            var isFolder: ObjCBool = false
            guard files.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue else { continue }
            try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// A run ended: its snapshots, plans and downloaded files go; ledgers stay.
    public func finishRun() {
        let files = FileManager.default
        for name in (try? files.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix("snapshot-") || name.hasPrefix("plan-") {
            try? files.removeItem(at: directory.appendingPathComponent(name))
        }
        try? files.removeItem(at: workDirectory)
    }

    /// Files a run may leave behind (a crash, a quit): the next launch's
    /// first look finds them and removes them.
    public var hasRunFiles: Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.contains { $0.hasPrefix("snapshot-") || $0.hasPrefix("plan-") }
            || FileManager.default.fileExists(atPath: workDirectory.path)
    }
}
