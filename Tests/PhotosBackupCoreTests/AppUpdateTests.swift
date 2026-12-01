import Foundation
import Testing
@testable import PhotosBackupCore

@Suite struct AppVersionTests {
    @Test func comparesPartsAsNumbers() throws {
        #expect(try #require(AppVersion("0.10.0")) > #require(AppVersion("0.9.9")))
        #expect(try #require(AppVersion("1.0.0")) > #require(AppVersion("0.99.99")))
        #expect(try #require(AppVersion("0.6.4")) == #require(AppVersion("0.6.4")))
        #expect(AppVersion("0.6.4")?.description == "0.6.4")
    }

    @Test(arguments: ["", "0.6", "0.6.4.1", "0.6.x", "v0.6.4", "0.6.4-preview.1", "0..4", "-1.0.0", "0.6.4 ", "Development build", "1.2.３"])
    func refusesWhatIsNotThreeNumbers(text: String) {
        #expect(AppVersion(text) == nil)
    }
}

@Suite struct AppUpdateFeedTests {
    private static let hex = String(repeating: "ab", count: 32)

    private static func asset(_ name: String, tag: String, digest: String? = "sha256:\(hex)", host: String = "github.com", scheme: String = "https") -> [String: Any] {
        var asset: [String: Any] = [
            "name": name, "size": 42_173_116,
            "browser_download_url": "\(scheme)://\(host)/ayush5harma/google-photos-backup/releases/download/\(tag)/\(name)",
        ]
        if let digest { asset["digest"] = digest }
        return asset
    }

    private static func release(_ tag: String, prerelease: Bool = false, draft: Bool = false, assets: [[String: Any]]? = nil) -> [String: Any] {
        let version = String(tag.dropFirst())
        return [
            "tag_name": tag, "draft": draft, "prerelease": prerelease,
            "html_url": "https://github.com/ayush5harma/google-photos-backup/releases/tag/\(tag)",
            "assets": assets ?? [
                asset("Photos-Backup-\(version)-macOS-arm64.dmg", tag: tag),
                asset("Photos-Backup-\(version)-macOS-x86_64.dmg", tag: tag, digest: "sha256:\(String(repeating: "cd", count: 32))"),
                asset("Photos-Backup-\(version)-Android.apk", tag: tag),
            ],
        ]
    }

    private static func list(_ releases: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: releases)
    }

    private static func page(_ tag: String) -> URL {
        URL(string: "https://github.com/ayush5harma/google-photos-backup/releases/tag/\(tag)")!
    }

    @Test func theNewestStableReleaseIsOfferedWithThisMacsImage() throws {
        // The order GitHub serves (newest published first) is not relied on.
        let data = try Self.list([Self.release("v0.6.3"), Self.release("v0.10.0"), Self.release("v0.9.9")])
        let arm = try AppUpdateFeed.evaluate(data, current: "0.6.4", architecture: "arm64")
        let url = URL(string: "https://github.com/ayush5harma/google-photos-backup/releases/download/v0.10.0/Photos-Backup-0.10.0-macOS-arm64.dmg")!
        #expect(arm == .available(version: "0.10.0", page: Self.page("v0.10.0"), download: AppUpdateAsset(url: url, sha256: Self.hex, size: 42_173_116)))

        let intel = try AppUpdateFeed.evaluate(data, current: "0.6.4", architecture: "x86_64")
        guard case .available(_, _, let download?) = intel else {
            Issue.record("expected an Intel image, got \(intel)")
            return
        }
        #expect(download.url.lastPathComponent == "Photos-Backup-0.10.0-macOS-x86_64.dmg")
        #expect(download.sha256 == String(repeating: "cd", count: 32))
    }

    @Test func theSameOrAnOlderReleaseIsUpToDate() throws {
        let data = try Self.list([Self.release("v0.6.4"), Self.release("v0.6.3")])
        #expect(try AppUpdateFeed.evaluate(data, current: "0.6.4", architecture: "arm64") == .upToDate(current: "0.6.4"))
        #expect(try AppUpdateFeed.evaluate(data, current: "0.7.0", architecture: "arm64") == .upToDate(current: "0.7.0"))
        #expect(try AppUpdateFeed.evaluate(try Self.list([]), current: "0.6.4", architecture: "arm64") == .upToDate(current: "0.6.4"))
    }

    @Test func previewsDraftsAndOddTagsAreNeverOffered() throws {
        let data = try Self.list([
            Self.release("v0.7.0", prerelease: true),
            Self.release("v0.8.0", draft: true),
            // A preview that someone forgot to mark as a pre-release.
            Self.release("v0.6.5-ios-preview.1"),
            Self.release("v0.6.5-preview.2"),
            Self.release("0.9.0"),
            Self.release("v0.6.4"),
        ])
        #expect(try AppUpdateFeed.evaluate(data, current: "0.6.4", architecture: "arm64") == .upToDate(current: "0.6.4"))
    }

    @Test(arguments: [
        nil, "", "sha256:", "sha256:\(String(repeating: "ab", count: 31))", "sha256:\(String(repeating: "zz", count: 32))",
        "sha1:\(String(repeating: "ab", count: 20))", String(repeating: "ab", count: 32),
    ] as [String?])
    func anImageWithoutAUsableChecksumIsNotInstalled(digest: String?) throws {
        let data = try Self.list([Self.release("v0.7.0", assets: [Self.asset("Photos-Backup-0.7.0-macOS-arm64.dmg", tag: "v0.7.0", digest: digest)])])
        #expect(try AppUpdateFeed.evaluate(data, current: "0.6.4", architecture: "arm64") == .available(version: "0.7.0", page: Self.page("v0.7.0"), download: nil))
    }

    @Test func anUppercaseChecksumIsReadAsLowercase() throws {
        let data = try Self.list([Self.release("v0.7.0", assets: [
            Self.asset("Photos-Backup-0.7.0-macOS-arm64.dmg", tag: "v0.7.0", digest: "sha256:\(Self.hex.uppercased())"),
        ])])
        guard case .available(_, _, let download?) = try AppUpdateFeed.evaluate(data, current: "0.6.4", architecture: "arm64") else {
            Issue.record("expected a download")
            return
        }
        #expect(download.sha256 == Self.hex)
    }

    @Test func anImageServedFromElsewhereOrWithoutTLSIsNotInstalled() throws {
        for (host, scheme) in [("github.com.example.net", "https"), ("example.com", "https"), ("github.com", "http")] {
            let data = try Self.list([Self.release("v0.7.0", assets: [
                Self.asset("Photos-Backup-0.7.0-macOS-arm64.dmg", tag: "v0.7.0", host: host, scheme: scheme),
            ])])
            #expect(try AppUpdateFeed.evaluate(data, current: "0.6.4", architecture: "arm64") == .available(version: "0.7.0", page: Self.page("v0.7.0"), download: nil))
        }
    }

    @Test func aReleaseWithoutThisMacsImageSendsThePersonToItsPage() throws {
        // Only the other architecture, another platform, another version's file and a near-miss name.
        let data = try Self.list([Self.release("v0.7.0", assets: [
            Self.asset("Photos-Backup-0.7.0-macOS-x86_64.dmg", tag: "v0.7.0"),
            Self.asset("Photos-Backup-0.7.0-Android.apk", tag: "v0.7.0"),
            Self.asset("Photos-Backup-0.6.4-macOS-arm64.dmg", tag: "v0.7.0"),
            Self.asset("Photos-Backup-0.7.0-macOS-arm64.dmg.sha256", tag: "v0.7.0"),
        ])])
        #expect(try AppUpdateFeed.evaluate(data, current: "0.6.4", architecture: "arm64") == .available(version: "0.7.0", page: Self.page("v0.7.0"), download: nil))
    }

    @Test func aCopyWithoutAVersionCannotDecide() throws {
        let data = try Self.list([Self.release("v0.7.0")])
        #expect(throws: AppUpdateCheckError.noVersion("Development build")) {
            try AppUpdateFeed.evaluate(data, current: "Development build", architecture: "arm64")
        }
    }

    @Test func anAnswerThatIsNotAReleaseListIsAnError() {
        // What GitHub sends when the rate limit is spent.
        let limited = Data(#"{"message":"API rate limit exceeded","documentation_url":"https://docs.github.com"}"#.utf8)
        #expect(throws: AppUpdateCheckError.unreadableList) {
            try AppUpdateFeed.evaluate(limited, current: "0.6.4", architecture: "arm64")
        }
    }

    @Test func aFixtureOnLoopbackIsAcceptedOnlyWhenAskedFor() throws {
        let data = try Self.list([Self.release("v9.9.9", assets: [
            Self.asset("Photos-Backup-9.9.9-macOS-arm64.dmg", tag: "v9.9.9", host: "127.0.0.1", scheme: "http"),
        ])])
        #expect(try AppUpdateFeed.evaluate(data, current: "0.6.4", architecture: "arm64") == .available(version: "9.9.9", page: Self.page("v9.9.9"), download: nil))
        guard case .available(_, _, .some) = try AppUpdateFeed.evaluate(data, current: "0.6.4", architecture: "arm64", assetScheme: "http", assetHost: "127.0.0.1") else {
            Issue.record("expected the fixture's image to be accepted")
            return
        }
    }

    @Test func theAssetNameMatchesWhatReleasesCarry() {
        // Photos-Backup-0.6.4-macOS-arm64.dmg is on the v0.6.4 release (read 2026-12-01).
        #expect(AppUpdateFeed.assetName(version: "0.6.4", architecture: "arm64") == "Photos-Backup-0.6.4-macOS-arm64.dmg")
        #expect(["arm64", "x86_64"].contains(AppUpdateFeed.architecture))
    }
}
