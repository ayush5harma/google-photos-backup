import Foundation
import PhotosBackupCore

/// Where a download waits to be installed: the image and, beside it, the
/// record of how much of each part has arrived.
struct AppUpdateFiles: Sendable {
    private static let prefix = "photos-backup-download-"
    private static let keptFor: TimeInterval = 7 * 24 * 60 * 60

    /// The temporary folder, as before 2026-12-27. A sandboxed debug run has a
    /// folder of its own, so that it never removes the installed app's download.
    var folder = AppEnvironment.isSandboxed ? AppEnvironment.cachesDirectory : FileManager.default.temporaryDirectory

    /// Named after what it must hash to: another release never continues it.
    func image(sha256: String) -> URL { folder.appendingPathComponent("\(Self.prefix)\(sha256.lowercased()).dmg") }
    static func record(for image: URL) -> URL { image.appendingPathExtension("json") }
    /// A single stream is written here, so that the parts stay until it is whole.
    static func wholeStream(for image: URL) -> URL { image.appendingPathExtension("whole") }

    static func discard(_ image: URL) {
        for file in [image, record(for: image), wholeStream(for: image)] { try? FileManager.default.removeItem(at: file) }
    }

    /// Removes every download but the one for `sha256`, and that one too when
    /// it has not been written to for a week.
    func keepOnly(sha256: String?, now: Date = Date()) {
        let wanted = sha256.map { image(sha256: $0).lastPathComponent }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(Self.prefix) {
            let file = folder.appendingPathComponent(name)
            let written = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            let isWanted = wanted.map { name == $0 || name.hasPrefix($0 + ".") } ?? false
            if !isWanted || written.map({ now.timeIntervalSince($0) > Self.keptFor }) ?? true {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}

/// The live download: https on every redirect, a size cap, progress as a
/// fraction when the size is known. The image is asked for in parts over
/// connections of their own (SegmentedDownload says why), and what has arrived
/// stays on disk for the next try. The caller checks the whole file's SHA-256.
struct AppUpdateDownload: Sendable {
    var files = AppUpdateFiles()
    /// A debug build's fixture on loopback is plain http; nothing else may be.
    var allowInsecureHost: String?
    /// How long one request may bring no data.
    var idleTimeout: TimeInterval = 30
    var pause: @Sendable (_ seconds: Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    /// What each request did, for the by-hand check against GitHub.
    var observe: (@Sendable (URLSessionTaskMetrics) -> Void)?

    static let fetch: AppUpdateInstaller.Fetch = { try await AppUpdateDownload().run($0, progress: $1) }

    static func fetch(allowingInsecureHost host: String) -> AppUpdateInstaller.Fetch {
        { try await AppUpdateDownload(allowInsecureHost: host).run($0, progress: $1) }
    }

    /// The disk image, whole but not yet checked. A failure or a cancellation
    /// leaves what arrived, for the next call to continue from.
    func run(_ asset: AppUpdateAsset, progress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        do {
            return try await download(asset, progress: progress)
        } catch let failure as AppUpdateFailure {
            throw failure
        } catch let refusal as Refusal {
            throw AppUpdateFailure.downloadFailed(refusal.reason)
        } catch {
            if Task.isCancelled { throw AppUpdateFailure.downloadFailed("it was cancelled") }
            throw AppUpdateFailure.downloadFailed(error.localizedDescription)
        }
    }

    private func download(_ asset: AppUpdateAsset, progress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        guard allowed(asset.url) else { throw AppUpdateFailure.downloadFailed("its address is not https") }
        let size = asset.size.flatMap { $0 > 0 ? $0 : nil }
        if let size, size > AppUpdateInstaller.maxBytes { throw Self.tooLarge }
        try FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: true)
        files.keepOnly(sha256: asset.sha256)

        let image = files.image(sha256: asset.sha256)
        let meter = Meter(total: size, progress: progress)
        if let size {
            do {
                try await inParts(asset, size: size, to: image, meter: meter)
                return image
            } catch is NoRanges {}
        }
        try await inOneStream(asset, size: size, to: image, meter: meter)
        // Kept after an update that could not be put in place, it is not asked for again.
        if let size {
            let have = SegmentedDownload.parts(of: size).map { $0.upperBound - $0.lowerBound }
            Self.save(DownloadRecord(sha256: asset.sha256, size: size, have: have), for: image)
        }
        return image
    }

    private func inParts(_ asset: AppUpdateAsset, size: Int64, to image: URL, meter: Meter) async throws {
        let record = AppUpdateFiles.record(for: image)
        let onDisk = (try? FileManager.default.attributesOfItem(atPath: image.path))?[.size] as? Int64
        var have = onDisk.flatMap { onDisk in
            (try? Data(contentsOf: record)).flatMap { DownloadRecord.resume($0, sha256: asset.sha256, size: size, onDisk: onDisk) }
        }
        if have == nil { AppUpdateFiles.discard(image) }
        let parts = SegmentedDownload.parts(of: size)
        have = have ?? parts.map { _ in 0 }
        let file = try PartFile(image)
        defer { file.close() }
        let counts = Counts(DownloadRecord(sha256: asset.sha256, size: size, have: have!), file: file, image: image, meter: meter)
        // Also when it fails or is cancelled: the next try goes on from here.
        defer { counts.save() }
        counts.start()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, part) in parts.enumerated() where counts.have(index) < part.upperBound - part.lowerBound {
                group.addTask { try await fetch(part, index, of: asset, into: counts) }
            }
            // The first part to give up ends the others: throwing out of the
            // group cancels them, which waitForAll() would not.
            for try await _ in group {}
        }
    }

    /// One part, asked for again from where it stopped until it is whole.
    private func fetch(_ part: Range<Int64>, _ index: Int, of asset: AppUpdateAsset, into counts: Counts) async throws {
        let length = part.upperBound - part.lowerBound
        var retry = PartRetry(received: counts.total)
        while counts.have(index) < length {
            try Task.checkCancellation()
            let from = part.lowerBound + counts.have(index)
            do {
                try await get(asset.url, range: from..<part.upperBound, accept: { response in
                    switch SegmentedDownload.answer(status: response.statusCode,
                                                    contentRange: response.value(forHTTPHeaderField: "Content-Range"),
                                                    from: from, size: counts.size) {
                    case .part: return
                    case .oneStream: throw NoRanges()
                    case .refused(let retry):
                        let reason = response.statusCode == 206
                            ? "the server sent something other than the part asked for"
                            : "the server answered \(response.statusCode)"
                        throw Refusal(reason: reason, retry: retry)
                    }
                }, receive: { data in
                    try counts.write(data, part: index, at: part.lowerBound, length: length)
                })
                if counts.have(index) < length { throw Refusal(reason: "the connection closed early", retry: true) }
            } catch let error where Self.mayPass(error) {
                try Task.checkCancellation()
                guard let seconds = retry.failed(received: counts.total) else { throw error }
                try await pause(seconds)
            }
        }
    }

    /// For a host that will not give parts, and a release that lists no size.
    private func inOneStream(_ asset: AppUpdateAsset, size: Int64?, to image: URL, meter: Meter) async throws {
        let whole = AppUpdateFiles.wholeStream(for: image)
        try? FileManager.default.removeItem(at: whole)
        defer { try? FileManager.default.removeItem(at: whole) }
        let file = try PartFile(whole)
        defer { file.close() }
        let received = Total()
        // A complete answer of another length (an error or a proxy's page) must
        // not take the place of the parts.
        let other = Refusal(reason: "the server sent something other than the update", retry: false)
        try await get(asset.url, range: nil, accept: { response in
            guard response.statusCode == 200 else { throw Refusal(reason: "the server answered \(response.statusCode)", retry: false) }
            if let size, response.expectedContentLength >= 0, response.expectedContentLength != size { throw other }
            meter.expect(response.expectedContentLength)
        }, receive: { data in
            let at = received.value
            guard at + Int64(data.count) <= AppUpdateInstaller.maxBytes else { throw Self.tooLarge }
            try file.write(data, at: at)
            meter.show(received.add(Int64(data.count)))
        })
        if let size, received.value != size { throw other }
        meter.show(received.value, always: true)
        guard rename(whole.path, image.path) == 0 else { throw PartFile.failure() }
    }

    /// One request, from the asset's own address every time so that the storage
    /// host's signed address is fresh. A session of its own gives it a
    /// connection of its own: one shared session would put the parts on one
    /// HTTP/2 connection, which the host limits as a whole.
    private func get(_ url: URL, range: Range<Int64>?,
                     accept: @escaping @Sendable (HTTPURLResponse) throws -> Void,
                     receive: @escaping @Sendable (Data) throws -> Void) async throws {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: idleTimeout)
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
            // Ranges count the bytes as sent, so they must not be sent compressed.
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = idleTimeout
        configuration.timeoutIntervalForResource = 30 * 60
        let exchange = Exchange(headers: request.allHTTPHeaderFields ?? [:], allowed: allowed,
                                accept: accept, receive: receive, observe: observe)
        let session = URLSession(configuration: configuration, delegate: exchange, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await exchange.run(session.dataTask(with: request))
    }

    private func allowed(_ url: URL?) -> Bool {
        guard let url else { return false }
        if url.scheme == "https" { return true }
        return allowInsecureHost != nil && url.scheme == "http" && url.host == allowInsecureHost
    }

    private static var tooLarge: AppUpdateFailure {
        .downloadFailed("it is larger than \(AppUpdateInstaller.maxBytes / 1024 / 1024) MB")
    }

    /// A connection that could not be made or broke, a timeout, a server's own
    /// fault: whatever the system reports, in whichever error domain. A refusal
    /// of ours (a full disk among them) says for itself.
    private static func mayPass(_ error: Error) -> Bool {
        if error is NoRanges { return false }
        return (error as? Refusal)?.retry ?? true
    }

    fileprivate static func save(_ record: DownloadRecord, for image: URL) {
        // Written whole and renamed over the last one; a record that cannot be
        // saved only costs the next try its head start.
        try? JSONEncoder().encode(record).write(to: AppUpdateFiles.record(for: image), options: .atomic)
    }
}

/// The host gives no parts.
private struct NoRanges: Error {}

/// An answer that is not the bytes asked for.
private struct Refusal: Error {
    let reason: String
    let retry: Bool
}

/// The file being written, at any offset from any part's thread.
private final class PartFile: @unchecked Sendable {
    private let descriptor: Int32

    init(_ url: URL) throws {
        // O_NOFOLLOW: the name can be guessed, so a link left there is not written through.
        descriptor = open(url.path, O_CREAT | O_WRONLY | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.failure() }
    }

    /// The last system call's error, as one that is not tried again.
    static func failure() -> Error {
        let reason = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO).localizedDescription
        return Refusal(reason: "it could not be saved (\(reason))", retry: false)
    }

    func write(_ data: Data, at offset: Int64) throws {
        try data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let wrote = pwrite(descriptor, bytes.baseAddress! + done, bytes.count - done, off_t(offset) + off_t(done))
                if wrote < 0, errno == EINTR { continue }
                guard wrote > 0 else { throw Self.failure() }
                done += wrote
            }
        }
    }

    func close() { _ = Darwin.close(descriptor) }
}

/// Passes the bytes on disk to the progress callback: only rising ones, also
/// across a second try that starts over in one stream.
private final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64?
    private var shown = DownloadProgress()
    private let progress: @Sendable (Double?) -> Void

    init(total: Int64?, progress: @escaping @Sendable (Double?) -> Void) {
        (self.total, self.progress) = (total, progress)
    }

    /// The length a server announces, for a release that lists none.
    func expect(_ length: Int64) {
        lock.withLock { if total == nil, length > 0 { total = length } }
    }

    func show(_ bytes: Int64, always: Bool = false) {
        // Called under the lock, so that two parts cannot pass their counts on out of order.
        lock.withLock {
            guard shown.shows(bytes, at: .now, always: always) else { return }
            progress(total.map { min(1, Double(bytes) / Double($0)) })
        }
    }
}

private final class Total: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0
    var value: Int64 { lock.withLock { bytes } }
    func add(_ more: Int64) -> Int64 {
        lock.withLock {
            bytes += more
            return bytes
        }
    }
}

/// What each part holds: counted after the write, saved about once a second.
private final class Counts: @unchecked Sendable {
    private let lock = NSLock()
    private var record: DownloadRecord
    private var savedAt = ContinuousClock.now
    private let file: PartFile
    private let image: URL
    private let meter: Meter

    let size: Int64

    init(_ record: DownloadRecord, file: PartFile, image: URL, meter: Meter) {
        (self.record, self.size, self.file, self.image, self.meter) = (record, record.size, file, image, meter)
    }

    var total: Int64 { lock.withLock { record.have.reduce(0, +) } }
    func have(_ part: Int) -> Int64 { lock.withLock { record.have[part] } }

    /// What is already on disk, before anything is asked for.
    func start() {
        save()
        meter.show(total, always: true)
    }

    /// Bytes past the end of the part are dropped, whatever the server sends.
    func write(_ data: Data, part: Int, at start: Int64, length: Int64) throws {
        let have = have(part)
        let taken = data.prefix(Int(min(Int64(data.count), length - have)))
        guard !taken.isEmpty else { return }
        try file.write(taken, at: start + have)
        let (bytes, due) = lock.withLock {
            record.have[part] += Int64(taken.count)
            let due = ContinuousClock.now - savedAt >= .seconds(1)
            return (record.have.reduce(0, +), due)
        }
        if due { save() }
        meter.show(bytes, always: bytes == size)
    }

    func save() {
        lock.withLock {
            savedAt = .now
            AppUpdateDownload.save(record, for: image)
        }
    }
}

/// One GET: the answer is judged before any byte of it is taken, and every
/// redirect must pass the same rule as the first address.
private final class Exchange: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let headers: [String: String]
    private let allowed: @Sendable (URL?) -> Bool
    private let accept: @Sendable (HTTPURLResponse) throws -> Void
    private let receive: @Sendable (Data) throws -> Void
    private let observe: (@Sendable (URLSessionTaskMetrics) -> Void)?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?
    /// Why this side ended the request. Only the delegate's queue touches it.
    private var refusal: Error?

    init(headers: [String: String], allowed: @escaping @Sendable (URL?) -> Bool,
         accept: @escaping @Sendable (HTTPURLResponse) throws -> Void, receive: @escaping @Sendable (Data) throws -> Void,
         observe: (@Sendable (URLSessionTaskMetrics) -> Void)?) {
        (self.headers, self.allowed, self.accept, self.receive, self.observe) = (headers, allowed, accept, receive, observe)
    }

    /// Returns once no more of the answer can be written.
    func run(_ task: URLSessionDataTask) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let done: Result<Void, Error>? = lock.withLock {
                    if result == nil { self.continuation = continuation }
                    return result
                }
                if let done { continuation.resume(with: done) } else { task.resume() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func finish(_ outcome: Result<Void, Error>) {
        let waiting: CheckedContinuation<Void, Error>? = lock.withLock {
            guard result == nil else { return nil }
            result = outcome
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: outcome)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard allowed(request.url) else { return completionHandler(nil) }
        // The range must reach the host that serves the file.
        var next = request
        for (name, value) in headers { next.setValue(value, forHTTPHeaderField: name) }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let response = response as? HTTPURLResponse, allowed(response.url) else {
                throw Refusal(reason: "no answer", retry: false)
            }
            try accept(response)
            completionHandler(.allow)
        } catch {
            refusal = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard refusal == nil else { return }
        do {
            try receive(data)
        } catch {
            refusal = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        observe?(metrics)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish((refusal ?? error).map(Result.failure) ?? .success(()))
    }
}
