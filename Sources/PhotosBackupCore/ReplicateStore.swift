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
    /// The phone keeps the folder out of iCloud and computer backups, which
    /// would otherwise carry album titles and file names off the device.
    private let excludedFromBackup: Bool

    public init(supportDirectory: URL, excludedFromBackup: Bool = false) {
        directory = supportDirectory.appendingPathComponent(Self.folderName, isDirectory: true)
        self.excludedFromBackup = excludedFromBackup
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

    /// What became of the ledgers of a removed account that did not stay.
    public struct LedgerStrip: Equatable, Sendable {
        /// Could not be read or rewritten, so deleted rather than left with titles.
        public var deleted = 0
        /// Neither rewritten nor deleted: album titles may still be in these.
        public var stuck = 0
    }

    /// An account was removed. The ledgers it shared with each other account,
    /// as reference and as target, are kept for when it is added again,
    /// without their album titles. Without one, the next plan creates a second
    /// album beside a paired album that has since been renamed or shared
    /// (measured with the planner, 2026-12-23). The titles are the one thing
    /// in a ledger that says what the owner has: the rest is content hashes,
    /// album ids and hashed account ids. A ledger is named by a hash of the
    /// pair, so the pairs are enumerated rather than found by name.
    @discardableResult
    public func stripLedgers(of account: String, among others: [String]) -> LedgerStrip {
        stripLedgers(of: account, among: others, write: Self.replace)
    }

    func stripLedgers(of account: String, among others: [String], write: (Data, URL) throws -> Void) -> LedgerStrip {
        let files = FileManager.default
        var result = LedgerStrip()
        for other in others where other != account {
            for url in [ledgerURL(reference: account, target: other), ledgerURL(reference: other, target: account)] {
                // A write the bridge did not finish leaves a temp file beside
                // the ledger, named after it, titles and all.
                for name in (try? files.contentsOfDirectory(atPath: directory.path)) ?? []
                where name.hasPrefix(url.lastPathComponent + ".") && name.hasSuffix(".tmp") {
                    let leftover = directory.appendingPathComponent(name)
                    if (try? files.removeItem(at: leftover)) == nil { result.stuck += 1 }
                }
                guard files.fileExists(atPath: url.path) else { continue }
                do {
                    try write(Self.withoutTitles(Data(contentsOf: url)), url)
                } catch {
                    if (try? files.removeItem(at: url)) == nil { result.stuck += 1 } else { result.deleted += 1 }
                }
            }
        }
        return result
    }

    /// A shape this cannot vouch for throws, so no title slips through unseen.
    private static func withoutTitles(_ data: Data) throws -> Data {
        guard var ledger = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let albums = ledger["albums"] as? [String: [String: Any]] else { throw CocoaError(.fileReadCorruptFile) }
        // The planner reads a record's "target" and "members" and takes a
        // missing title as empty.
        ledger["albums"] = albums.mapValues { record in record.filter { $0.key != "title" } }
        return try JSONSerialization.data(withJSONObject: ledger)
    }

    /// Owner-only from the start, then a rename over the old file.
    private static func replace(_ data: Data, at url: URL) throws {
        let files = FileManager.default
        let temporary = url.appendingPathExtension("\(UUID().uuidString).tmp")
        guard files.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // rename(2), not replaceItemAt, which gives the new file the old one's mode (measured by the store test).
        guard rename(temporary.path, url.path) == 0 else {
            try? files.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Creates the folder and the work folder, both 0700.
    public func prepare() throws {
        let files = FileManager.default
        for folder in [directory, workDirectory] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // A folder that already existed keeps its mode through createDirectory.
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            // Data Protection: what the engine creates inside inherits the
            // class. Not `.complete`, which would take the files away from a
            // run the moment the phone is locked.
            #if os(iOS)
            try files.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: folder.path)
            #endif
        }
        if excludedFromBackup {
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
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
