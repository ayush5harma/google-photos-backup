import Foundation
@testable import PhotosBackupCore

/// A made-up WhatsApp data folder in a temporary directory: the three tables
/// with only the columns the reader may use (so a query that asks for any
/// other one fails here), and tiny files that are not real media.
final class WhatsAppFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("wa-\(UUID().uuidString)", isDirectory: true)
    /// What the person picks when they pick the folder's parent.
    let parent: URL
    let data: URL
    let scratch: URL
    private(set) var database: SQLiteDatabase?
    private var sessions = 0
    private var messages = 0

    init(folderName: String = "group.net.whatsapp.WhatsApp.shared", wal: Bool = false) throws {
        parent = root.appendingPathComponent("picked", isDirectory: true)
        data = parent.appendingPathComponent(folderName, isDirectory: true)
        scratch = root.appendingPathComponent("scratch", isDirectory: true)
        for folder in [data.appendingPathComponent("Message/Media", isDirectory: true), scratch] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        database = try SQLiteDatabase(creating: data.appendingPathComponent("ChatStorage.sqlite"))
        if wal {
            try sql("PRAGMA journal_mode=WAL")
            // Rows stay in -wal until the test asks for a checkpoint.
            try sql("PRAGMA wal_autocheckpoint=0")
        }
        try sql("""
        CREATE TABLE ZWACHATSESSION (Z_PK INTEGER PRIMARY KEY, ZCONTACTJID TEXT, ZPARTNERNAME TEXT, \
        ZSESSIONTYPE INTEGER, ZARCHIVED INTEGER, ZHIDDEN INTEGER, ZREMOVED INTEGER)
        """)
        try sql("""
        CREATE TABLE ZWAMESSAGE (Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER, ZMESSAGEDATE TIMESTAMP, \
        ZMESSAGETYPE INTEGER, ZISFROMME INTEGER)
        """)
        try sql("""
        CREATE TABLE ZWAMEDIAITEM (Z_PK INTEGER PRIMARY KEY, ZMEDIALOCALPATH TEXT, ZMESSAGE INTEGER, \
        ZFILESIZE INTEGER, ZMOVIEDURATION INTEGER)
        """)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func sql(_ statement: String, _ bindings: [SQLiteDatabase.Value] = []) throws {
        try database?.query(statement, bindings) { _ in }
    }

    /// Closing the last connection folds a WAL back in and removes its files.
    func close() { database = nil }

    @discardableResult
    func chat(_ name: String?, jid: String, archived: Bool = false, hidden: Bool = false, removed: Bool = false) throws -> Int {
        sessions += 1
        try sql("""
        INSERT INTO ZWACHATSESSION (Z_PK, ZCONTACTJID, ZPARTNERNAME, ZARCHIVED, ZHIDDEN, ZREMOVED) \
        VALUES (\(sessions), ?, \(name == nil ? "NULL" : "?"), \(archived ? 1 : 0), \(hidden ? 1 : 0), \(removed ? 1 : 0))
        """, [.text(jid)] + (name.map { [.text($0)] } ?? []))
        return sessions
    }

    /// One message with its media row. `path` is ZMEDIALOCALPATH.
    func media(chat: Int, path: String?, type: Int = 1, date: Double? = 700_000_000) throws {
        messages += 1
        try sql("""
        INSERT INTO ZWAMESSAGE (Z_PK, ZCHATSESSION, ZMESSAGEDATE, ZMESSAGETYPE) \
        VALUES (\(messages), \(chat), \(date.map { "\($0)" } ?? "NULL"), \(type))
        """)
        try sql("INSERT INTO ZWAMEDIAITEM (ZMEDIALOCALPATH, ZMESSAGE) VALUES (\(path == nil ? "NULL" : "?"), \(messages))",
                path.map { [.text($0)] } ?? [])
    }

    /// Writes `content` where ZMEDIALOCALPATH `path` points.
    @discardableResult
    func file(_ path: String, _ content: String) throws -> URL {
        let url = data.appendingPathComponent("Message/\(path)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        return url
    }

    /// Every file under the picked folder with its bytes.
    func contents() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: parent.path) {
            let url = parent.appendingPathComponent(path)
            if (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
                result[path] = try Data(contentsOf: url)
            } else {
                result[path] = Data()
            }
        }
        return result
    }

    func scan(picked: URL? = nil, known: [WhatsAppFileStamp: String] = [:]) throws -> WhatsAppScanReport {
        try WhatsAppMediaReader(picked: picked ?? data, temporaryDirectory: scratch, known: known).scan()
    }
}
