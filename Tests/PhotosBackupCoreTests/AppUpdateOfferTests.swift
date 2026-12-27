import Foundation
import Testing
@testable import PhotosBackupCore

@Suite struct AppUpdateScheduleTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func preferences(automatic: Bool = true, checkedAgo: TimeInterval? = nil, failedAgo: TimeInterval? = nil) -> AppUpdatePreferences {
        var preferences = AppUpdatePreferences()
        preferences.automatic = automatic
        preferences.lastCheck = checkedAgo.map { now.addingTimeInterval(-$0) }
        preferences.lastFailure = failedAgo.map { now.addingTimeInterval(-$0) }
        return preferences
    }

    @Test func theSwitchIsOnByDefaultAndAFirstCheckIsDue() {
        #expect(AppUpdatePreferences().automatic)
        #expect(AppUpdatePreferences().isCheckDue(now: now, atStart: false, running: "0.11.1"))
    }

    @Test func nothingIsDueWhileTheSwitchIsOff() {
        #expect(!preferences(automatic: false).isCheckDue(now: now, atStart: false, running: "0.11.1"))
        #expect(!preferences(automatic: false, checkedAgo: 90 * 3600).isCheckDue(now: now, atStart: false, running: "0.11.1"))
        #expect(!preferences(automatic: false, failedAgo: 90 * 3600).isCheckDue(now: now, atStart: false, running: "0.11.1"))
    }

    @Test func aCheckIsDueMoreThanADayAfterTheLast() {
        #expect(!preferences(checkedAgo: 60).isCheckDue(now: now, atStart: false, running: "0.11.1"))
        #expect(!preferences(checkedAgo: 24 * 3600).isCheckDue(now: now, atStart: false, running: "0.11.1"))
        #expect(preferences(checkedAgo: 24 * 3600 + 1).isCheckDue(now: now, atStart: false, running: "0.11.1"))
    }

    @Test func afterAFailureTheNextTryIsNotSoonerThanAnHour() {
        #expect(!preferences(failedAgo: 3599).isCheckDue(now: now, atStart: false, running: "0.11.1"))
        #expect(preferences(failedAgo: 3600).isCheckDue(now: now, atStart: false, running: "0.11.1"))
        // The failure is the newer of the two: the old success does not shorten the hour.
        #expect(!preferences(checkedAgo: 48 * 3600, failedAgo: 60).isCheckDue(now: now, atStart: false, running: "0.11.1"))
        #expect(preferences(checkedAgo: 48 * 3600, failedAgo: 3600).isCheckDue(now: now, atStart: false, running: "0.11.1"))
        // A success since the failure puts the day back.
        #expect(!preferences(checkedAgo: 2 * 3600, failedAgo: 3 * 3600).isCheckDue(now: now, atStart: false, running: "0.11.1"))
    }

    @Test func aTimeFromTheFutureDoesNotHoldChecksBack() {
        // The clock was set back after the last check.
        #expect(preferences(checkedAgo: -40 * 24 * 3600).isCheckDue(now: now, atStart: false, running: "0.11.1"))
        #expect(preferences(failedAgo: -40 * 24 * 3600).isCheckDue(now: now, atStart: false, running: "0.11.1"))
    }

    /// A process that has just started, with `found` remembered from before.
    private func dueAtStart(_ found: String?, running: String = "0.11.1", skipped: String? = nil,
                            automatic: Bool = true, checkedAgo: TimeInterval? = 3600, failedAgo: TimeInterval? = nil) -> Bool {
        var preferences = preferences(automatic: automatic, checkedAgo: checkedAgo, failedAgo: failedAgo)
        preferences.newestFound = found
        preferences.skippedVersion = skipped
        return preferences.isCheckDue(now: now, atStart: true, running: running)
    }

    @Test func aStartWithAnUpdateWaitingIsDueInsideTheDay() {
        #expect(dueAtStart("0.12.0"))
        #expect(dueAtStart("0.13.0", skipped: "0.12.0"))
    }

    @Test func aStartWithNothingWaitingKeepsTheDay() {
        #expect(!dueAtStart(nil))
        #expect(!dueAtStart("0.12.0", skipped: "0.12.0"))
        // Installed since, or a build with no version to compare.
        #expect(!dueAtStart("0.11.1"))
        #expect(!dueAtStart("0.12.0", running: "Development build"))
    }

    @Test func aStartStillWaitsAnHourAfterAFailureAndObeysTheSwitch() {
        #expect(!dueAtStart("0.12.0", checkedAgo: 2 * 3600, failedAgo: 600))
        #expect(dueAtStart("0.12.0", checkedAgo: 2 * 3600, failedAgo: 3600))
        #expect(!dueAtStart("0.12.0", automatic: false))
    }

    @Test func comingBackToTheAppKeepsTheDayEvenWithAnUpdateWaiting() {
        var waiting = preferences(checkedAgo: 3600)
        waiting.newestFound = "0.12.0"
        #expect(!waiting.isCheckDue(now: now, atStart: false, running: "0.11.1"))
    }

    @Test func theResultOfACheckIsRemembered() {
        var preferences = AppUpdatePreferences()
        preferences.checked(at: now, succeeded: false)
        #expect(preferences.lastFailure == now)
        #expect(preferences.lastCheck == nil)
        preferences.checked(at: now.addingTimeInterval(3600), succeeded: true)
        #expect(preferences.lastCheck == now.addingTimeInterval(3600))
        #expect(preferences.lastFailure == nil)
    }

    @Test func preferencesSurviveBeingSavedAndAnEmptyRecordReadsAsTheDefaults() throws {
        var preferences = AppUpdatePreferences()
        preferences.automatic = false
        preferences.lastCheck = now
        preferences.skippedVersion = "0.12.0"
        preferences.newestFound = "0.13.0"
        let data = try JSONEncoder().encode(preferences)
        #expect(try JSONDecoder().decode(AppUpdatePreferences.self, from: data) == preferences)
        #expect(try JSONDecoder().decode(AppUpdatePreferences.self, from: Data("{}".utf8)) == AppUpdatePreferences())
    }
}

@Suite struct AppUpdateOfferRuleTests {
    private func offer(_ version: String) -> AppUpdateOffer {
        AppUpdateOffer(version: version, page: URL(string: "https://github.com/x")!, canInstall: true,
                       notes: AppReleaseNotes(releases: [], wasCut: false))
    }

    @Test func aNewerVersionIsShown() {
        #expect(offer("0.12.0").shows(running: "0.11.1", skipped: nil, later: nil, askedByPerson: false))
        #expect(!offer("0.11.1").shows(running: "0.11.1", skipped: nil, later: nil, askedByPerson: false))
        #expect(!offer("0.11.0").shows(running: "0.11.1", skipped: nil, later: nil, askedByPerson: true))
        #expect(!offer("0.12.0").shows(running: "Development build", skipped: nil, later: nil, askedByPerson: false))
    }

    @Test func aSkippedVersionStaysHiddenUntilANewerOneExists() {
        #expect(!offer("0.12.0").shows(running: "0.11.1", skipped: "0.12.0", later: nil, askedByPerson: false))
        #expect(!offer("0.11.2").shows(running: "0.11.1", skipped: "0.12.0", later: nil, askedByPerson: false))
        #expect(offer("0.12.1").shows(running: "0.11.1", skipped: "0.12.0", later: nil, askedByPerson: false))
        #expect(offer("0.100.0").shows(running: "0.11.1", skipped: "0.99.0", later: nil, askedByPerson: false))
    }

    @Test func aManualCheckStillShowsASkippedVersion() {
        #expect(offer("0.12.0").shows(running: "0.11.1", skipped: "0.12.0", later: nil, askedByPerson: true))
    }

    @Test func laterHidesThatVersionButNotANewerOne() {
        #expect(!offer("0.12.0").shows(running: "0.11.1", skipped: nil, later: "0.12.0", askedByPerson: false))
        #expect(!offer("0.12.0").shows(running: "0.11.1", skipped: nil, later: "0.12.0", askedByPerson: true))
        #expect(offer("0.12.1").shows(running: "0.11.1", skipped: nil, later: "0.12.0", askedByPerson: false))
    }
}

@Suite struct AppReleaseNotesTests {
    private static func release(_ tag: String, body: String? = "notes", published: String? = "2026-12-26T08:23:45Z",
                                prerelease: Bool = false, draft: Bool = false) -> [String: Any] {
        var release: [String: Any] = [
            "tag_name": tag, "draft": draft, "prerelease": prerelease, "assets": [],
            "html_url": "https://github.com/ayush5harma/google-photos-backup/releases/tag/\(tag)",
        ]
        release["body"] = body ?? NSNull()
        release["published_at"] = published ?? NSNull()
        return release
    }

    private static func list(_ releases: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: releases)
    }

    @Test func everyStableReleaseNewerThanThisOneNewestFirst() throws {
        // Served out of order, with what must never be listed.
        let data = try Self.list([
            Self.release("v0.11.0", body: "eleven"),
            Self.release("v0.13.0", body: "thirteen", published: "2027-01-05T10:00:00Z"),
            Self.release("v0.14.0", prerelease: true),
            Self.release("v0.15.0", draft: true),
            Self.release("v0.12.1-preview.1"),
            Self.release("v0.11.1", body: "running"),
            Self.release("v0.12.0", body: nil, published: nil),
        ])
        let notes = try AppUpdateFeed.notes(data, current: "0.11.1", offered: "0.13.0")
        #expect(notes.releases.map(\.version) == ["0.13.0", "0.12.0"])
        #expect(notes.releases.map(\.body) == ["thirteen", ""])
        #expect(notes.releases.map(\.date) == [Date(timeIntervalSince1970: 1_799_143_200), nil])
        #expect(!notes.wasCut)
    }

    /// Twenty thousand characters can still be thousands of rows to lay out.
    @Test func noMoreThanTwoThousandBlocksAreDrawn() throws {
        #expect(AppReleaseNotes.blockLimit == 2_000)
        let data = try Self.list([
            Self.release("v0.14.0", body: String(repeating: "- a\n", count: 1_500)),
            Self.release("v0.13.0", body: String(repeating: "- b\n", count: 1_500)),
            Self.release("v0.12.0", body: "never reached"),
        ])
        let notes = try AppUpdateFeed.notes(data, current: "0.11.1", offered: "0.14.0")
        #expect(notes.wasCut)
        #expect(notes.releases.map(\.version) == ["0.14.0", "0.13.0"])
        #expect(notes.releases.map(\.blocks.count) == [1_500, 500])
    }

    @Test func upToDateHasNoNotes() throws {
        let data = try Self.list([Self.release("v0.11.1")])
        #expect(try AppUpdateFeed.notes(data, current: "0.11.1", offered: "0.11.1") == AppReleaseNotes(releases: [], wasCut: false))
    }

    @Test func onlyWhatTheUpdateBringsIsListed() throws {
        let data = try Self.list([Self.release("v0.14.0"), Self.release("v0.13.0"), Self.release("v0.12.0")])
        let notes = try AppUpdateFeed.notes(data, current: "0.11.1", offered: "0.13.0")
        #expect(notes.releases.map(\.version) == ["0.13.0", "0.12.0"])
    }

    @Test func cutNotesSendThePersonToEveryRelease() {
        let page = URL(string: "https://github.com/ayush5harma/google-photos-backup/releases/tag/v0.13.0")!
        func offer(cut: Bool) -> AppUpdateOffer {
            AppUpdateOffer(version: "0.13.0", page: page, canInstall: true, notes: AppReleaseNotes(releases: [], wasCut: cut))
        }
        #expect(offer(cut: false).notesPage == page)
        #expect(offer(cut: true).notesPage.absoluteString == "https://github.com/ayush5harma/google-photos-backup/releases")
    }

    @Test func theNotesAreCutAtTwentyThousandCharacters() throws {
        #expect(AppReleaseNotes.limit == 20_000)
        let data = try Self.list([
            Self.release("v0.14.0", body: String(repeating: "a", count: 12_000)),
            Self.release("v0.13.0", body: String(repeating: "b", count: 12_000)),
            Self.release("v0.12.0", body: "never reached"),
        ])
        let notes = try AppUpdateFeed.notes(data, current: "0.11.1", offered: "0.14.0")
        #expect(notes.wasCut)
        #expect(notes.releases.map(\.version) == ["0.14.0", "0.13.0"])
        #expect(notes.releases.map(\.body.count) == [12_000, 8_000])
    }

    @Test func notesOfExactlyTheLimitAreNotCut() throws {
        let data = try Self.list([Self.release("v0.12.0", body: String(repeating: "a", count: 20_000))])
        let notes = try AppUpdateFeed.notes(data, current: "0.11.1", offered: "0.12.0")
        #expect(!notes.wasCut)
        #expect(notes.releases.first?.body.count == 20_000)
    }

    @Test func theLimitCountsScalarsSoStackedMarksCannotGetPast() throws {
        // One character to a reader, 30,001 to the screen that draws it.
        let data = try Self.list([Self.release("v0.12.0", body: "e" + String(repeating: "\u{301}", count: 30_000))])
        let notes = try AppUpdateFeed.notes(data, current: "0.11.1", offered: "0.12.0")
        #expect(notes.wasCut)
        #expect(notes.releases.first?.body.unicodeScalars.count == 20_000)
    }

    @Test func whatCannotBeDecidedIsAnError() {
        #expect(throws: AppUpdateCheckError.noVersion("Development build")) {
            try AppUpdateFeed.notes(Data("[]".utf8), current: "Development build", offered: "0.12.0")
        }
        #expect(throws: AppUpdateCheckError.unreadableList) {
            try AppUpdateFeed.notes(Data("{}".utf8), current: "0.11.1", offered: "0.12.0")
        }
    }
}

@Suite struct ReleaseMarkdownTests {
    private typealias Span = ReleaseMarkdown.Span

    private func plain(_ text: String) -> [Span] { [Span(text)] }

    @Test func headingsBulletsAndParagraphs() {
        let blocks = ReleaseMarkdown.blocks("""
        A maintenance release.\r
        It goes on.\r
        \r
        ## Downloads ##\r
        - one\r
          still one\r
          - nested\r
        * two\r
        1. first\r
        ---\r
        ### C#
        """)
        #expect(blocks == [
            .paragraph(plain("A maintenance release. It goes on.")),
            .heading(level: 2, plain("Downloads")),
            .item(marker: "\u{2022}", depth: 0, plain("one still one")),
            .item(marker: "\u{2022}", depth: 1, plain("nested")),
            .item(marker: "\u{2022}", depth: 0, plain("two")),
            .item(marker: "1.", depth: 0, plain("first")),
            .heading(level: 3, plain("C#")),
        ])
    }

    @Test func boldAndInlineCode() {
        #expect(ReleaseMarkdown.spans("**Mac:** `a_b**c` and **`x`** end") == [
            Span("Mac:", bold: true), Span(" "), Span("a_b**c", code: true), Span(" and "),
            Span("x", bold: true, code: true), Span(" end"),
        ])
    }

    @Test func whatIsNotClosedIsShownAsWritten() {
        #expect(ReleaseMarkdown.spans("2 ** 3, a ` tick, [open and (paren") == plain("2 ** 3, a ` tick, [open and (paren"))
        #expect(ReleaseMarkdown.spans(#"\*\*not bold\*\*"#) == plain("**not bold**"))
    }

    @Test func linksAreShownAsTheirTextAndImagesAreNotLoaded() {
        #expect(ReleaseMarkdown.spans("see [the page](https://example.com/a_(b)) now") == plain("see the page now"))
        #expect(ReleaseMarkdown.spans("![a chart](https://example.com/c.png)") == plain("a chart"))
        #expect(ReleaseMarkdown.spans("[![badge](https://example.com/b.svg)](https://example.com)") == plain("badge"))
        #expect(ReleaseMarkdown.spans("[`code` link](https://example.com)") == [Span("code", code: true), Span(" link")])
        #expect(ReleaseMarkdown.spans("<https://example.com/x>") == plain("https://example.com/x"))
    }

    @Test func commentsAreDroppedAndHTMLStaysText() {
        #expect(ReleaseMarkdown.blocks("<!-- Release notes generated\nby a tool -->\n<b>v<major></b>") == [
            .paragraph(plain("<b>v<major></b>")),
        ])
    }

    @Test func fencedCodeIsKeptAsWritten() {
        #expect(ReleaseMarkdown.blocks("```sh\nrm **x**\n  [a](b)\n```\nafter") == [
            .code("rm **x**\n  [a](b)"),
            .paragraph(plain("after")),
        ])
        // A cut can end the notes inside a fence.
        #expect(ReleaseMarkdown.blocks("```\nleft open") == [.code("left open")])
    }

    @Test func backticksAroundWordsAtTheStartOfALineAreNotAFence() {
        #expect(ReleaseMarkdown.blocks("```code``` is new\n\n- after") == [
            .paragraph([Span("code", code: true), Span(" is new")]),
            .item(marker: "\u{2022}", depth: 0, plain("after")),
        ])
        // Inside a fence, only a bare line of backticks closes it.
        #expect(ReleaseMarkdown.blocks("```\n```not the end\n```\nafter") == [
            .code("```not the end"),
            .paragraph(plain("after")),
        ])
    }

    @Test func hostileNestingDoesNotHang() {
        let started = Date()
        _ = ReleaseMarkdown.blocks(String(repeating: "[", count: 20_000))
        _ = ReleaseMarkdown.blocks(String(repeating: "[a](", count: 5_000))
        _ = ReleaseMarkdown.blocks(String(repeating: "`[**", count: 5_000))
        #expect(Date().timeIntervalSince(started) < 5)
    }

    /// U+2028 and U+0085 end a line to some pattern engines and not to others;
    /// here a line of them is read once.
    @Test func oneLongLineWithOtherLineBreaksDoesNotHang() {
        let started = Date()
        for separator in ["\u{2028}", "\u{85}"] {
            for piece in ["[a", "**a", "<http://", "<!--", "`", "![", "# ", "- ", "1. "] {
                _ = ReleaseMarkdown.blocks(String(repeating: piece + separator, count: 20_000 / (piece.count + 1)))
            }
        }
        #expect(Date().timeIntervalSince(started) < 10)
    }

    /// Marks that have to be put into order before two characters can be
    /// compared: the input a review measured at about 15 seconds.
    @Test func marksOutOfOrderBehindAutolinksDoNotHang() {
        let start = String(repeating: "<http://", count: 250)
        let room = AppReleaseNotes.limit - start.unicodeScalars.count - 1
        let letter = "a" + String(repeating: "\u{301}\u{316}", count: room / 2)
        let started = Date()
        _ = ReleaseMarkdown.blocks(start + letter)
        #expect(Date().timeIntervalSince(started) < 2)
    }

    /// One character can carry thousands of combining marks, and comparing it
    /// costs that much every time.
    @Test func stackedCombiningMarksDoNotHang() {
        let heavy = "a" + String(repeating: "\u{301}", count: 8_000)
        let started = Date()
        _ = ReleaseMarkdown.blocks(String(repeating: "<http://", count: 240) + heavy)
        _ = ReleaseMarkdown.blocks(String(repeating: "[", count: 1_900) + heavy)
        _ = ReleaseMarkdown.blocks(String(repeating: "\u{e9}", count: 10_000) + String(repeating: "<!---->", count: 1_400))
        #expect(Date().timeIntervalSince(started) < 5)
    }
}
