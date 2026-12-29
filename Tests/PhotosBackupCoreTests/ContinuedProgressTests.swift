import Testing
@testable import PhotosBackupCore

@Suite struct ContinuedProgressTests {
    @Test func nudgesMoveWithinTheItemInHandAndStopShortOfTheNext() {
        var progress = ContinuedProgress()
        progress.report(done: 1, total: 3, reading: false, nudge: false)
        #expect(progress.completed == 1000 && progress.total == 3000)
        for _ in 0..<2000 { progress.report(done: 1, total: 3, reading: false, nudge: true) }
        #expect(progress.completed == 1999)
    }

    /// With the Photos items done, reading a large WhatsApp folder has nothing
    /// else to move.
    @Test func aReadStillToComeLeavesRoomToMove() {
        for items in [0, 10] {
            var progress = ContinuedProgress()
            progress.report(done: items, total: items, reading: true, nudge: false)
            let before = progress.completed
            progress.report(done: items, total: items, reading: true, nudge: true)
            #expect(progress.completed == before + 1)
            #expect(progress.completed < progress.total)
        }
    }
}
