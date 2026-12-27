import CryptoKit
import Foundation
import Network
import PhotosBackupCore
import Testing
@testable import PhotosBackup

private let mib = 1 << 20

/// The update's download against a host on loopback: nothing leaves this Mac,
/// and every file is written to a folder of the test's own.
@Suite(.serialized, .timeLimit(.minutes(2))) struct AppUpdateDownloadTests {
    private let folder: URL
    private let waits = Recorder<Int>()
    private let progress = Recorder<Double>()

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("gpb-download-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    // MARK: Fixtures

    private func download(_ url: URL, _ file: Data, size: Int64?? = nil, idle: TimeInterval = 30) async throws -> URL {
        let waits = waits, progress = progress
        var download = AppUpdateDownload(files: AppUpdateFiles(folder: folder), allowInsecureHost: "127.0.0.1")
        download.idleTimeout = idle
        download.pause = { waits.add($0) }
        let asset = AppUpdateAsset(url: url, sha256: Self.sha(file), size: size ?? Int64(file.count))
        return try await download.run(asset) { if let fraction = $0 { progress.add(fraction) } }
    }

    private static func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Bytes that differ from one place to the next, so a part written at the wrong offset shows.
    private static func content(_ count: Int) -> Data {
        var state: UInt64 = 7
        return Data((0..<count).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 56)
        })
    }

    private func image(_ file: Data) -> URL { AppUpdateFiles(folder: folder).image(sha256: Self.sha(file)) }

    private func have(_ file: Data) -> [Int64]? {
        let data = try? Data(contentsOf: AppUpdateFiles.record(for: image(file)))
        return data.flatMap { try? JSONDecoder().decode(DownloadRecord.self, from: $0) }?.have
    }

    /// What an earlier try left: the first bytes of each part, and the record of them.
    private func leave(_ file: Data, have: [Int64]) throws {
        var kept = Data(count: file.count)
        for (part, count) in zip(SegmentedDownload.parts(of: Int64(file.count)), have) {
            let range = Int(part.lowerBound)..<Int(part.lowerBound + count)
            kept.replaceSubrange(range, with: file[range])
        }
        try kept.write(to: image(file))
        try JSONEncoder().encode(DownloadRecord(sha256: Self.sha(file), size: Int64(file.count), have: have))
            .write(to: AppUpdateFiles.record(for: image(file)))
    }

    private func names() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) }

    private func failure(_ work: () async throws -> URL) async -> String? {
        do {
            _ = try await work()
            return nil
        } catch let failure as AppUpdateFailure {
            return failure.description
        } catch {
            return "not an AppUpdateFailure: \(error)"
        }
    }

    // MARK: Tests

    @Test func thePartsAreAskedForAtTheSameTime() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(8 * mib + 11)
        // No request is answered until all eight have arrived.
        let host = try await RangeHost.start(file, holdUntil: 8)
        defer { host.stop() }

        let result = try await download(host.url, file)

        #expect(result == image(file))
        #expect(try Data(contentsOf: result) == file)
        let parts = SegmentedDownload.parts(of: Int64(file.count))
        #expect(Set(host.asked.compactMap(\.range)) == Set(parts.map { Int($0.lowerBound)...Int($0.upperBound) - 1 }))
        #expect(host.asked.count == 8)
        #expect(host.asked.allSatisfy { $0.headers["accept-encoding"] == "identity" })
        #expect(progress.all == progress.all.sorted())
        #expect(progress.all.first == 0)
        #expect(progress.all.last == 1)
        #expect(have(file) == parts.map { Int64($0.count) })
    }

    @Test func aPartCutOffIsAskedForFromWhereItStopped() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(2 * mib)
        let host = try await RangeHost.start(file)
        defer { host.stop() }
        let broke = Once()
        host.answer = { ask in ask.range?.lowerBound == mib && broke.first() ? host.part(ask, only: 1000) : nil }

        let result = try await download(host.url, file)

        #expect(try Data(contentsOf: result) == file)
        #expect(host.asked.count == 3)
        #expect(host.asked.contains { $0.range == (mib + 1000)...(2 * mib - 1) })
        #expect(waits.all == [1])
    }

    @Test func aPartThatStopsSendingIsAskedForAgain() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(mib)
        let host = try await RangeHost.start(file)
        defer { host.stop() }
        host.answer = { ask in ask.number == 1 ? host.part(ask, only: 100, then: .hang) : nil }

        let result = try await download(host.url, file, idle: 3)

        #expect(try Data(contentsOf: result) == file)
        #expect(host.asked.map(\.range) == [0...(mib - 1), 100...(mib - 1)])
    }

    @Test func fiveFailuresWithoutANewByteGiveUpAndKeepWhatArrived() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(mib)
        let host = try await RangeHost.start(file)
        defer { host.stop() }
        host.answer = { ask in ask.number == 1 ? host.part(ask, only: 700) : .status(500) }

        let reason = await failure { try await download(host.url, file) }

        #expect(reason == "The update could not be downloaded: the server answered 500")
        // The one that brought 700 bytes, then five that brought nothing.
        #expect(host.asked.count == 6)
        #expect(waits.all == [1, 1, 2, 4, 8])
        #expect(have(file) == [700])
        #expect(try Data(contentsOf: image(file)).prefix(700) == file.prefix(700))
    }

    @Test func aConnectionThatCannotBeMadeIsAFailedTry() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(mib)
        let host = try await RangeHost.start(file)
        // Nothing listens on the port once the host has stopped.
        host.stop()
        try await Task.sleep(for: .milliseconds(200))

        let reason = await failure { try await download(host.url, file, idle: 2) }

        #expect(reason?.hasPrefix("The update could not be downloaded: ") == true)
        #expect(waits.all == [1, 2, 4, 8])
    }

    @Test(arguments: [403, 404, 206]) func aBadAnswerIsNotAskedAgainAndKeepsWhatArrived(status: Int) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(2 * mib)
        try leave(file, have: [Int64(mib), 700])
        let host = try await RangeHost.start(file)
        defer { host.stop() }
        // 206 here is a partial answer for another file.
        host.answer = { ask in
            status == 206 ? RangeHost.Reply(status: 206, headers: ["Content-Range": "bytes \(mib + 700)-\(2 * mib - 1)/\(3 * mib)"],
                                            body: Data(count: 10)) : .status(status)
        }

        let reason = await failure { try await download(host.url, file) }

        let expected = status == 206 ? "the server sent something other than the part asked for" : "the server answered \(status)"
        #expect(reason == "The update could not be downloaded: \(expected)")
        #expect(host.asked.count == 1)
        #expect(have(file) == [Int64(mib), 700])
        #expect(try Data(contentsOf: image(file)).prefix(mib + 700) == file.prefix(mib + 700))
    }

    @Test func onePartGivingUpEndsTheOthersAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(2 * mib)
        let host = try await RangeHost.start(file, holdUntil: 2)
        defer { host.stop() }
        host.answer = { ask in ask.range?.lowerBound == 0 ? .status(404) : host.part(ask, only: 400, then: .hang) }
        let start = ContinuousClock.now

        let reason = await failure { try await download(host.url, file) }

        #expect(reason == "The update could not be downloaded: the server answered 404")
        // Well inside the 30 s the other part's silence is allowed.
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(host.asked.count == 2)
    }

    @Test func aDownloadCutOffContinuesFromWhatIsOnDisk() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(2 * mib)
        try leave(file, have: [Int64(mib), 3000])
        let host = try await RangeHost.start(file)
        defer { host.stop() }

        let result = try await download(host.url, file)

        #expect(try Data(contentsOf: result) == file)
        #expect(host.asked.map(\.range) == [(mib + 3000)...(2 * mib - 1)])
        #expect(progress.all.first == Double(mib + 3000) / Double(2 * mib))
        #expect(progress.all.last == 1)
    }

    @Test func everyPartAlreadyOnDiskAsksForNothing() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(2 * mib)
        try leave(file, have: [Int64(mib), Int64(mib)])
        let host = try await RangeHost.start(file)
        defer { host.stop() }

        let result = try await download(host.url, file)

        #expect(try Data(contentsOf: result) == file)
        #expect(host.asked.isEmpty)
        #expect(progress.all == [1])
    }

    @Test func anotherReleasesLeftoversAndWeekOldOnesAreRemoved() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(2 * mib)
        let files = AppUpdateFiles(folder: folder)
        try leave(file, have: [Int64(mib), 3000])
        let old = Date(timeIntervalSinceNow: -8 * 24 * 60 * 60)
        for kept in [image(file), AppUpdateFiles.record(for: image(file))] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: kept.path)
        }
        let other = files.image(sha256: String(repeating: "0", count: 64))
        try Data("another release".utf8).write(to: other)
        try Data("{}".utf8).write(to: AppUpdateFiles.record(for: other))
        try Data("someone else's".utf8).write(to: folder.appendingPathComponent("keep.txt"))
        let host = try await RangeHost.start(file)
        defer { host.stop() }

        _ = try await download(host.url, file)

        #expect(Set(host.asked.compactMap(\.range?.lowerBound)) == [0, mib], "a week-old partial starts clean")
        #expect(try names() == ["keep.txt", image(file).lastPathComponent, AppUpdateFiles.record(for: image(file)).lastPathComponent])
    }

    @Test func aHostWithoutRangesIsReadInOneStream() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(3 * mib)
        let host = try await RangeHost.start(file)
        defer { host.stop() }
        host.answer = { _ in host.whole() }

        let result = try await download(host.url, file)

        #expect(try Data(contentsOf: result) == file)
        #expect(host.asked.last?.range == nil)
        #expect(progress.all == progress.all.sorted())
        #expect(progress.all.last == 1)
        #expect(try names() == [result.lastPathComponent, AppUpdateFiles.record(for: result).lastPathComponent])
        // Kept after an update that could not be put in place, it is not asked for again.
        let before = host.asked.count
        _ = try await download(host.url, file)
        #expect(host.asked.count == before)
    }

    @Test func aFailedSingleStreamKeepsThePartsAndProgressNeverGoesBack() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(2 * mib)
        try leave(file, have: [Int64(mib), 0])
        let host = try await RangeHost.start(file)
        defer { host.stop() }
        host.answer = { ask in ask.range == nil ? host.part(ask, only: 10) : host.whole() }

        let reason = await failure { try await download(host.url, file) }

        #expect(reason?.hasPrefix("The update could not be downloaded: ") == true)
        #expect(host.asked.map(\.range) == [mib...(2 * mib - 1), nil])
        #expect(progress.all == [0.5])
        #expect(have(file) == [Int64(mib), 0])
        #expect(try Data(contentsOf: image(file)).prefix(mib) == file.prefix(mib))
        #expect(try names() == [image(file).lastPathComponent, AppUpdateFiles.record(for: image(file)).lastPathComponent])
    }

    @Test func aWholeAnswerOfAnotherLengthDoesNotReplaceTheParts() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(2 * mib)
        try leave(file, have: [Int64(mib), 700])
        let host = try await RangeHost.start(file)
        defer { host.stop() }
        // A proxy's or an error page, complete and with status 200.
        host.answer = { _ in RangeHost.Reply(status: 200, body: Data("<html>Blocked</html>".utf8)) }

        let reason = await failure { try await download(host.url, file) }

        #expect(reason == "The update could not be downloaded: the server sent something other than the update")
        #expect(have(file) == [Int64(mib), 700])
        #expect(try Data(contentsOf: image(file)).prefix(mib + 700) == file.prefix(mib + 700))
        #expect(try names() == [image(file).lastPathComponent, AppUpdateFiles.record(for: image(file)).lastPathComponent])
    }

    @Test func anUnknownSizeIsReadInOneStream() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(3 * mib)
        let host = try await RangeHost.start(file)
        defer { host.stop() }

        let result = try await download(host.url, file, size: .some(nil))

        #expect(try Data(contentsOf: result) == file)
        #expect(host.asked.map(\.range) == [nil])
    }

    @Test func aFileOverTheLimitIsNotAskedFor() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(10)
        let host = try await RangeHost.start(file)
        defer { host.stop() }

        let reason = await failure { try await download(host.url, file, size: AppUpdateInstaller.maxBytes + 1) }

        #expect(reason == "The update could not be downloaded: it is larger than 300 MB")
        #expect(host.asked.isEmpty)
    }

    @Test func everyRequestStartsAtTheAssetAddressAndKeepsItsRangeAcrossTheRedirect() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(mib)
        let host = try await RangeHost.start(file)
        defer { host.stop() }
        let broke = Once()
        host.answer = { ask in
            if ask.path == "/asset.dmg" { return .redirect(host.url.deletingLastPathComponent().appendingPathComponent("signed-\(ask.number)")) }
            return broke.first() ? host.part(ask, only: 500) : nil
        }

        let result = try await download(host.url, file)

        #expect(try Data(contentsOf: result) == file)
        #expect(host.asked.map(\.path) == ["/asset.dmg", "/signed-1", "/asset.dmg", "/signed-3"])
        #expect(host.asked.map(\.range) == [0...(mib - 1), 0...(mib - 1), 500...(mib - 1), 500...(mib - 1)])
    }

    @Test func aRedirectToAnotherPlainAddressIsRefused() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(2 * mib)
        let host = try await RangeHost.start(file)
        defer { host.stop() }
        // "localhost" is not the one host this test allows without https.
        let elsewhere = URL(string: "http://localhost:\(host.url.port!)/elsewhere")!
        host.answer = { ask in ask.path == "/asset.dmg" ? .redirect(elsewhere) : nil }

        let reason = await failure { try await download(host.url, file) }

        #expect(reason == "The update could not be downloaded: the server answered 302")
        #expect(host.asked.allSatisfy { $0.path == "/asset.dmg" })
        #expect(waits.all.isEmpty)
    }

    @Test func aPlainAddressWithoutTheExceptionIsNotAskedFor() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(mib)
        let host = try await RangeHost.start(file)
        defer { host.stop() }
        let download = AppUpdateDownload(files: AppUpdateFiles(folder: folder))
        let asset = AppUpdateAsset(url: host.url, sha256: Self.sha(file), size: Int64(file.count))

        let reason = await failure { try await download.run(asset) { _ in } }

        #expect(reason == "The update could not be downloaded: its address is not https")
        #expect(host.asked.isEmpty)
    }

    @Test func aCancelledDownloadEndsAtOnceAndKeepsWhatArrived() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.content(mib)
        let host = try await RangeHost.start(file)
        defer { host.stop() }
        host.answer = { ask in host.part(ask, only: 400, then: .hang) }
        let running = Task { try await download(host.url, file) }
        while (try? Data(contentsOf: image(file)).count) != 400 { try await Task.sleep(for: .milliseconds(10)) }
        let cancelled = ContinuousClock.now
        running.cancel()

        let reason = await failure { try await running.value }

        #expect(reason == "The update could not be downloaded: it was cancelled")
        #expect(ContinuousClock.now - cancelled < .seconds(10))
        #expect(have(file) == [400])
        #expect(host.asked.count == 1)
    }
}

/// Values a test gathers from other threads.
private final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    func add(_ value: Value) { lock.withLock { values.append(value) } }
    var all: [Value] { lock.withLock { values } }
}

/// True for the first caller only.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func first() -> Bool {
        lock.withLock {
            defer { used = true }
            return !used
        }
    }
}

/// A download host on loopback. It answers ranges honestly unless `answer` says otherwise.
private final class RangeHost: @unchecked Sendable {
    struct Ask: Sendable {
        var number: Int
        var path: String
        var headers: [String: String]
        var range: ClosedRange<Int>?
    }

    enum Ending: Sendable { case close, hang }

    struct Reply: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()
        /// The length announced, when it is more than `body` holds.
        var length: Int?
        var ending = Ending.close

        static func status(_ code: Int) -> Reply { Reply(status: code) }
        static func redirect(_ url: URL) -> Reply { Reply(status: 302, headers: ["Location": url.absoluteString]) }
    }

    let file: Data
    private(set) var url = URL(string: "http://127.0.0.1")!
    private let listener: NWListener
    private let lock = NSLock()
    private var _asked: [Ask] = []
    private var _answer: (@Sendable (Ask) -> Reply?)?
    private var held: [() -> Void] = []
    private var holdUntil: Int
    private var open: [NWConnection] = []

    var asked: [Ask] { lock.withLock { _asked } }
    var answer: (@Sendable (Ask) -> Reply?)? {
        get { lock.withLock { _answer } }
        set { lock.withLock { _answer = newValue } }
    }

    private init(file: Data, holdUntil: Int) throws {
        (self.file, self.holdUntil) = (file, holdUntil)
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
    }

    static func start(_ file: Data, holdUntil: Int = 0) async throws -> RangeHost {
        let host = try RangeHost(file: file, holdUntil: holdUntil)
        host.listener.newConnectionHandler = { [weak host] connection in
            guard let host else { return }
            host.lock.withLock { host.open.append(connection) }
            connection.start(queue: .global())
            host.read(connection, Data())
        }
        host.listener.start(queue: .global())
        while (host.listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        host.url = URL(string: "http://127.0.0.1:\(host.listener.port!.rawValue)/asset.dmg")!
        return host
    }

    func stop() {
        listener.cancel()
        lock.withLock { open }.forEach { $0.cancel() }
    }

    /// The honest answer to `ask`, or only its first `only` bytes.
    func part(_ ask: Ask, only: Int? = nil, then ending: Ending = .close) -> Reply {
        var reply: Reply
        if let range = ask.range {
            reply = Reply(status: 206, headers: ["Content-Range": "bytes \(range.lowerBound)-\(range.upperBound)/\(file.count)"],
                          body: file.subdata(in: range.lowerBound..<range.upperBound + 1))
        } else {
            reply = whole()
        }
        if let only {
            reply.length = reply.body.count
            reply.body = Data(reply.body.prefix(only))
            reply.ending = ending
        }
        return reply
    }

    func whole() -> Reply { Reply(status: 200, body: file) }

    private func read(_ connection: NWConnection, _ so: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, ended, error in
            guard let self, let data else { return }
            let request = so + data
            guard request.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if !ended, error == nil { read(connection, request) }
                return
            }
            respond(connection, to: String(decoding: request, as: UTF8.self))
        }
    }

    private func respond(_ connection: NWConnection, to request: String) {
        let lines = request.components(separatedBy: "\r\n")
        let path = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let range = headers["range"].flatMap { value -> ClosedRange<Int>? in
            let ends = value.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
            return ends.count == 2 ? ends[0]...ends[1] : nil
        }
        let ask = lock.withLock {
            let ask = Ask(number: _asked.count + 1, path: path, headers: headers, range: range)
            _asked.append(ask)
            return ask
        }
        let send = { [self] in self.send(answer?(ask) ?? part(ask), on: connection) }
        let ready: [() -> Void] = lock.withLock {
            held.append(send)
            guard _asked.count >= holdUntil else { return [] }
            defer { held = [] }
            return held
        }
        ready.forEach { $0() }
    }

    private func send(_ reply: Reply, on connection: NWConnection) {
        var head = "HTTP/1.1 \(reply.status) Reply\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n"
        head += "Content-Length: \(reply.length ?? reply.body.count)\r\n"
        for (name, value) in reply.headers { head += "\(name): \(value)\r\n" }
        connection.send(content: Data((head + "\r\n").utf8) + reply.body, completion: .contentProcessed { _ in
            guard reply.ending == .close else { return }
            // Long enough for a cut-off answer's bytes to be read before the end of them.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { connection.cancel() }
        })
    }
}
