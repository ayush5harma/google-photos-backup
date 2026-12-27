import Foundation
import Testing
@testable import PhotosBackupCore

private func run(uploaded: Int = 0, existing: Int = 0, failed: Int = 0, outcome: RunOutcome = .completed) -> RunRecord {
    RunRecord(kind: .photos, trigger: .shortcut, finishedAt: Date(), uploaded: uploaded, existing: existing,
              failed: failed, outcome: outcome)
}

@Suite struct ShortcutReportTests {
    @Test func countsWhatEveryAccountWasSent() {
        #expect(ShortcutReport.finished([run(uploaded: 2), run(uploaded: 1, existing: 4)])
            == "Sent 3 items to Google Photos. 4 were already there.")
        #expect(ShortcutReport.finished([run(uploaded: 1)]) == "Sent 1 item to Google Photos.")
    }

    @Test func saysWhenThereWasNothingNew() {
        #expect(ShortcutReport.finished([run()]) == "Nothing new to back up.")
        #expect(ShortcutReport.finished([run(existing: 2)]) == "Nothing new to send. 2 were already there.")
    }

    @Test func saysWhatFailed() {
        #expect(ShortcutReport.finished([run(uploaded: 1, failed: 2)])
            == "Sent 1 item to Google Photos. 2 failed; open Photos Backup to retry.")
        #expect(ShortcutReport.finished([run(uploaded: 1, outcome: .failed("Google refused the account."))])
            == "Sent 1 item to Google Photos. The backup stopped early: Google refused the account.")
    }

    @Test func aRunStillGoingSaysHowFarItGot() {
        #expect(ShortcutReport.unfinished(done: 3, total: 40)
            == "3 of 40 done so far. The rest carries on while iOS allows, and iOS is asked for more time later.")
        #expect(ShortcutReport.unfinished(done: 0, total: 0)
            == "Still checking. It carries on while iOS allows, and iOS is asked for more time later.")
    }

    @Test func aRunThatIsHeldSaysWhy() {
        #expect(ShortcutReport.unfinished(done: 0, total: 5, waiting: .onBattery)
            == "Paused on battery power. 0 of 5 done so far. The rest carries on while iOS allows, and iOS is asked for more time later.")
    }

    @Test func aShortcutsRunIsAutomaticAndKeepsToTheConditions() {
        #expect(RunTrigger.shortcut.isAutomatic)
        #expect(!RunTrigger.shortcut.overridesConditions)
        #expect(RunTrigger.shortcut.title == "Back Up Photos shortcut")
    }

    @Test func aBacklogTooLargeForTheActionSaysNothingWasSent() {
        let answer = ShortcutReport.tooMuch(waiting: 40)
        #expect(answer.hasPrefix("Nothing was sent yet: 40 items"))
        #expect(ShortcutReport.tooMuch(waiting: 1).contains("1 item is"))
    }
}
