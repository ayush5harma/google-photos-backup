import Foundation

/// A release version: three numbers, compared as numbers (0.10.0 is newer
/// than 0.9.9). Anything else (a preview tag, a development build with no
/// version) is not a version an update can be decided from.
public struct AppVersion: Comparable, Equatable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 6, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber), let number = Int(part) else { return nil }
            numbers.append(number)
        }
        (major, minor, patch) = (numbers[0], numbers[1], numbers[2])
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
    }
}

/// A release's disk image for this Mac: where it is and what it must hash to.
public struct AppUpdateAsset: Equatable, Sendable {
    public let url: URL
    /// Lowercase hex, from the release list GitHub serves.
    public let sha256: String
    public let size: Int64?

    public init(url: URL, sha256: String, size: Int64? = nil) {
        self.url = url
        self.sha256 = sha256
        self.size = size
    }
}

public enum AppUpdateCheck: Equatable, Sendable {
    case upToDate(current: String)
    /// `download` is nil when the release carries no disk image for this Mac
    /// that can be checked; the person is then sent to the release page.
    case available(version: String, page: URL, download: AppUpdateAsset?)
}

public enum AppUpdateCheckError: Error, Equatable, CustomStringConvertible {
    case noVersion(String)
    case unreadableList

    public var description: String {
        switch self {
        case .noVersion(let found):
            "This copy has no release version (\(found)), so it cannot tell whether a newer one exists."
        case .unreadableList:
            "GitHub's list of releases could not be read."
        }
    }
}

/// Reads the project's release list and decides whether a newer release
/// exists. Only stable releases count: a draft, a pre-release, or a tag that
/// is not exactly `v<major>.<minor>.<patch>` (the Windows and iOS previews
/// are tagged `v0.6.1-preview.2`, `v0.6.4-ios-preview.1`) is never offered.
public enum AppUpdateFeed {
    public static let releases = URL(string: "https://api.github.com/repos/ayush5harma/google-photos-backup/releases?per_page=30")!
    public static let latestPage = URL(string: "https://github.com/ayush5harma/google-photos-backup/releases/latest")!
    public static let releasesPage = URL(string: "https://github.com/ayush5harma/google-photos-backup/releases")!
    /// Release files are served from here; an asset anywhere else is refused.
    public static let assetHost = "github.com"

    public static func assetName(version: String, architecture: String) -> String {
        "Photos-Backup-\(version)-macOS-\(architecture).dmg"
    }

    /// The architecture this process was built for, as release files name it.
    /// An Intel build running under Rosetta stays on the Intel image: that is
    /// the copy the person installed.
    public static var architecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int64?
            let digest: String?
            let browser_download_url: URL
        }

        let tag_name: String
        let html_url: URL
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]?
        let body: String?
        let published_at: String?
    }

    /// The running version and the releases that may be offered to anyone.
    private static func stable(_ list: Data, current: String) throws -> (running: AppVersion, releases: [(AppVersion, Release)]) {
        guard let running = AppVersion(current) else { throw AppUpdateCheckError.noVersion(current) }
        guard let releases = try? JSONDecoder().decode([Release].self, from: list) else { throw AppUpdateCheckError.unreadableList }
        return (running, releases.compactMap { release in
            guard release.draft != true, release.prerelease != true, release.tag_name.hasPrefix("v"),
                  let version = AppVersion(String(release.tag_name.dropFirst())) else { return nil }
            return (version, release)
        })
    }

    /// 2026-12-27: what updating to `offered` brings, from the same answer the
    /// check reads. A release above the one on offer is not listed.
    public static func notes(_ list: Data, current: String, offered: String) throws -> AppReleaseNotes {
        let (running, releases) = try stable(list, current: current)
        var notes = AppReleaseNotes(releases: [], wasCut: false)
        var room = AppReleaseNotes.limit
        var rows = AppReleaseNotes.blockLimit
        guard let newest = AppVersion(offered) else { return notes }
        // Newest first, so a cut drops the oldest.
        for (version, release) in releases.filter({ $0.0 > running && $0.0 <= newest }).sorted(by: { $0.0 > $1.0 }) {
            guard room > 0, rows > 0 else {
                notes.wasCut = true
                break
            }
            let body = (release.body ?? "").unicodeScalars
            if body.count > room { notes.wasCut = true }
            let kept = String(String.UnicodeScalarView(body.prefix(room)))
            room -= kept.unicodeScalars.count
            let date = release.published_at.flatMap { try? Date($0, strategy: .iso8601) }
            var note = AppReleaseNote(version: version.description, date: date, body: kept)
            if note.blocks.count > rows {
                note.blocks = Array(note.blocks.prefix(rows))
                notes.wasCut = true
            }
            rows -= note.blocks.count
            notes.releases.append(note)
        }
        return notes
    }

    /// `assetScheme` and `assetHost` are parameters only so a debug build can
    /// be pointed at a fixture on loopback; releases use the defaults.
    public static func evaluate(
        _ list: Data, current: String, architecture: String = AppUpdateFeed.architecture,
        assetScheme: String = "https", assetHost: String = AppUpdateFeed.assetHost
    ) throws -> AppUpdateCheck {
        let (running, releases) = try stable(list, current: current)
        guard let (version, release) = releases.max(by: { $0.0 < $1.0 }), version > running else {
            return .upToDate(current: running.description)
        }
        let wanted = assetName(version: version.description, architecture: architecture)
        let download = (release.assets ?? []).first { $0.name == wanted }.flatMap { asset -> AppUpdateAsset? in
            guard asset.browser_download_url.scheme == assetScheme, asset.browser_download_url.host == assetHost,
                  let digest = asset.digest, digest.hasPrefix("sha256:") else { return nil }
            let hex = digest.dropFirst("sha256:".count).lowercased()
            guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
            return AppUpdateAsset(url: asset.browser_download_url, sha256: hex, size: asset.size)
        }
        return .available(version: version.description, page: release.html_url, download: download)
    }
}
