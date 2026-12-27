import Testing
@testable import PhotosBackupCore

/// What a window of about half a minute may start.
@Suite struct ShortWindowTests {
    private let photo = ShortWindow.estimate(.photo, pixels: 12_000_000, seconds: 0)

    @Test func aPhotoIsTakenForAFewMegabytes() {
        #expect((4_000_000...8_000_000).contains(photo))
        #expect(ShortWindow.estimate(.raw, pixels: 12_000_000, seconds: 0) >= 20_000_000)
    }

    @Test func aVideoGrowsWithItsLengthAndSize() {
        let short = ShortWindow.estimate(.video, pixels: 1920 * 1080, seconds: 5)
        #expect((5_000_000...15_000_000).contains(short))
        #expect(ShortWindow.estimate(.video, pixels: 1920 * 1080, seconds: 60) > ShortWindow.byteBudget)
        #expect(ShortWindow.estimate(.video, pixels: 3840 * 2160, seconds: 5) > 3 * short)
    }

    @Test func aBacklogFitsByBytesAndByCount() {
        #expect(ShortWindow.fits([photo, photo]))
        #expect(ShortWindow.fits([]))
        #expect(!ShortWindow.fits(Array(repeating: photo, count: 8)))
        #expect(!ShortWindow.fits(Array(repeating: 1000, count: ShortWindow.itemLimit + 1)))
        #expect(!ShortWindow.fits([ShortWindow.byteBudget + 1]))
    }

    /// Each account is sent its own copy: what counts is the bytes of all.
    @Test func anItemCostsItsSizeForEveryAccountThatWantsIt() {
        let sizes = ShortWindow.cost([["a", "b"], ["a"], ["a"]], sizes: ["a": 8_000_000, "b": 1_000_000])
        #expect(sizes.sorted() == [1_000_000, 24_000_000])
        #expect(!ShortWindow.fits(sizes))
        // Gone from Photos: the run sends nothing of it.
        #expect(ShortWindow.cost([["gone"]], sizes: [:]).isEmpty)
    }

    @Test func aRefreshTaskStartsOnlyABacklogThatFits() {
        #expect(ShortWindow.refreshMayStart([photo], unfinished: nil))
        #expect(!ShortWindow.refreshMayStart([], unfinished: nil))
        #expect(!ShortWindow.refreshMayStart([ShortWindow.byteBudget + 1], unfinished: nil))
    }

    /// The build on main had no refresh task, so sending a cut-off batch
    /// again at each one would be traffic it never made.
    @Test(arguments: [RunTrigger.background, .launch, .manual])
    func aRefreshTaskSendsNothingAgainAfterARunThatWasCutOff(trigger: RunTrigger) {
        var marks = ScheduleMarks()
        marks.started(trigger, at: .now, schedule: .throughTheDay)
        marks.cutOff(at: .now)
        for _ in 0..<5 { #expect(!ShortWindow.refreshMayStart([photo], unfinished: marks.unfinished)) }
        marks.ended()
        #expect(ShortWindow.refreshMayStart([photo], unfinished: marks.unfinished))
    }
}
