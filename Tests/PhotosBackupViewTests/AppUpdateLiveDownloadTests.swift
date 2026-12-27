import Foundation
import PhotosBackupCore
import Testing
@testable import PhotosBackup

/// By hand only, never in CI or a plain `swift test`: downloads a published
/// release's disk image from GitHub with the app's own code and compares it with
/// the digest GitHub lists for it.
///
///     UPDATE_DOWNLOAD_LIVE=1 swift test --filter AppUpdateLiveDownloadTests
@Suite struct AppUpdateLiveDownloadTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["UPDATE_DOWNLOAD_LIVE"] == "1"))
    func aPublishedImageDownloadsInPartsAndMatchesItsDigest() async throws {
        let api = URL(string: "https://api.github.com/repos/ayush5harma/google-photos-backup/releases/tags/v0.12.0")!
        let name = "Photos-Backup-0.12.0-macOS-arm64.dmg"
        struct Release: Decodable {
            struct Asset: Decodable {
                let name: String
                let size: Int64
                let digest: String
                let browser_download_url: URL
            }
            let assets: [Asset]
        }
        let (data, _) = try await URLSession(configuration: .ephemeral).data(from: api)
        let listed = try #require(try JSONDecoder().decode(Release.self, from: data).assets.first { $0.name == name })
        let asset = AppUpdateAsset(url: listed.browser_download_url,
                                   sha256: String(listed.digest.dropFirst("sha256:".count)), size: listed.size)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("gpb-download-live-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = LiveLog()
        var download = AppUpdateDownload(files: AppUpdateFiles(folder: folder))
        download.observe = { log.request($0) }
        download.pause = { seconds in
            log.line("a part waits \(seconds) s before its next try")
            try await Task.sleep(for: .seconds(seconds))
        }

        let start = ContinuousClock.now
        let image = try await download.run(asset) { log.progress($0) }
        let seconds = (ContinuousClock.now - start) / .seconds(1)

        log.line(String(format: "%lld bytes in %.1f s, %.0f bytes/s", listed.size, seconds, Double(listed.size) / seconds))
        log.line("connections (local ports) used: \(log.ports.count)")
        let actual = try AppUpdateInstaller.sha256(of: image)
        log.line("sha256 \(actual), GitHub lists \(asset.sha256)")
        #expect(actual == asset.sha256)
    }
}

/// Printed as it happens, so that a run that does not finish still says which
/// requests failed and after how long. Addresses are cut to their host: the
/// redirect's query is a signed, time-limited grant.
private final class LiveLog: @unchecked Sendable {
    private let lock = NSLock()
    private let start = ContinuousClock.now
    private var tenth = -1
    private var used: Set<Int> = []

    var ports: Set<Int> { lock.withLock { used } }

    func line(_ text: String) {
        let seconds = (ContinuousClock.now - start) / .seconds(1)
        FileHandle.standardError.write(Data(String(format: "live %7.1f s  %@\n", seconds, text).utf8))
    }

    func progress(_ fraction: Double?) {
        guard let fraction else { return }
        let step = lock.withLock {
            let step = Int(fraction * 10)
            guard step > tenth else { return false }
            tenth = step
            return true
        }
        if step { line("\(Int(fraction * 100))% on disk") }
    }

    func request(_ metrics: URLSessionTaskMetrics) {
        let hops = metrics.transactionMetrics.map { hop in
            if let port = hop.localPort, hop.request.url?.host() != "github.com" { _ = lock.withLock { used.insert(port) } }
            let status = (hop.response as? HTTPURLResponse).map { "\($0.statusCode)" } ?? "no answer"
            return "\(hop.request.url?.host() ?? "?") \(hop.remoteAddress ?? "-") \(hop.networkProtocolName ?? "-") \(status)"
        }
        let range = metrics.transactionMetrics.first?.request.value(forHTTPHeaderField: "Range") ?? "whole"
        line(String(format: "request %@ ended after %.1f s: %@", range, metrics.taskInterval.duration, hops.joined(separator: " -> ")))
    }
}
