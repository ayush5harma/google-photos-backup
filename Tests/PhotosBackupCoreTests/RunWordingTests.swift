import Testing
@testable import PhotosBackupCore

/// What the iPhone says about a run. Seen on a phone on 2026-12-29: "Backing
/// up \u{00B7} 281 of 281" for minutes after the last upload, and "Backing up
/// \u{00B7} 0 of 0" after runs with nothing new.
@Suite struct RunWordingTests {
    @Test func anAccountHasNoRunLineOnceTheRunIsOver() {
        #expect(RunWording.accountLine(isActive: false, counts: (281, 281), activity: nil) == nil)
        #expect(RunWording.accountLine(isActive: false, counts: (0, 0), activity: nil) == nil)
        #expect(RunWording.accountLine(isActive: true, counts: nil, activity: .archiving) == nil)
    }

    @Test func aRunWithACountShowsIt() {
        #expect(RunWording.accountLine(isActive: true, counts: (3, 12), activity: nil) == "Backing up \u{00B7} 3 of 12")
        #expect(RunWording.progress(done: 3, total: 12, activity: nil) == "3 of 12")
    }

    @Test func workWithNoCountSaysWhatItIs() {
        #expect(RunWording.progress(done: 0, total: 0, activity: nil) == "Checking for new items")
        #expect(RunWording.progress(done: 0, total: 0, activity: .readingWhatsApp) == "Reading WhatsApp")
        #expect(RunWording.progress(done: 281, total: 281, activity: .archiving) == "Archiving")
        #expect(RunWording.accountLine(isActive: true, counts: (281, 281), activity: .archiving) == "Archiving")
        #expect(RunWording.accountLine(isActive: true, counts: (0, 0), activity: nil) == "Checking for new items")
    }

    private func path(_ interface: NetworkInterface, expensive: Bool) -> NetworkConditions {
        NetworkConditions(online: true, expensive: expensive, constrained: false, interface: interface)
    }

    private func link(_ network: NetworkConditions?, _ speed: Double?, running: Bool = true, total: Int = 12,
                      activity: RunActivity? = nil) -> String? {
        RunWording.link(isRunning: running, total: total, activity: activity, network: network, bytesPerSecond: speed)
    }

    /// Seen on a phone on 2026-12-29: a whole run over mobile data at about
    /// 100 KB/s, and nothing said either.
    @Test func mobileDataAndAHotspotAreSaidInWords() {
        #expect(link(path(.cellular, expensive: true), nil) == "Backing up over mobile data")
        #expect(link(path(.wifi, expensive: true), 1_200_000) == "Backing up over mobile data, 1.2 MB/s")
    }

    @Test func elsewhereOnlyTheSpeedIsShownAndNothingWithoutOne() {
        #expect(link(path(.wifi, expensive: false), 1_200_000) == "1.2 MB/s")
        #expect(link(path(.wifi, expensive: false), nil) == nil)
        #expect(link(nil, nil) == nil)
    }

    /// A slow link is the case the line is for: it must not read 0.0 MB/s.
    @Test func aSlowLinkIsGivenInKilobytes() {
        #expect(link(nil, 40_000) == "40 KB/s")
        #expect(link(nil, 999_600) == "1.0 MB/s")
        #expect(link(nil, 0) == "0 KB/s")
    }

    @Test func nothingIsSaidOfTheLinkWhileNothingIsUploaded() {
        let mobile = path(.cellular, expensive: true)
        #expect(link(mobile, 1_000, running: false) == nil)
        #expect(link(mobile, 1_000, total: 0) == nil)
        #expect(link(mobile, 1_000, activity: .readingWhatsApp) == nil)
        #expect(link(mobile, 1_000, activity: .archiving) == nil)
    }
}
