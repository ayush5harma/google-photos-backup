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
}
