import Foundation
import Testing
@testable import PhotosBackupCore

/// What "Once a day at" and the intervals owe, the rule the Android app
/// follows too.
private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/New_York")!
    return calendar
}()

private func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: 2027, month: 6, day: day, hour: hour, minute: minute))!
}

private let night = BackupSchedule.daily(hour: 23, minute: 30)

private func due(_ schedule: BackupSchedule, _ now: Date, _ marks: ScheduleMarks) -> Bool {
    schedule.isDue(now: now, lastRun: marks.countedRun, chosen: marks.countedChoice, calendar: calendar)
}

/// An automatic run that started then.
private func ran(at date: Date) -> ScheduleMarks {
    var marks = ScheduleMarks()
    marks.started(.background, at: date)
    return marks
}

@Suite struct ScheduleOwedTests {
    @Test func aSlotIsStillOwedAfterMidnight() {
        #expect(due(night, at(3, 0, 20), ran(at: at(1, 23, 31))))
    }

    @Test func aRunStartedBeforeTheSlotDoesNotSettleIt() {
        #expect(due(night, at(1, 23, 45), ran(at: at(1, 23, 20))))
    }

    @Test func missedSlotsNeverPileUp() {
        var marks = ran(at: at(1, 23, 31))
        #expect(due(night, at(6, 9), marks))
        marks.started(.background, at: at(6, 9))
        #expect(!due(night, at(6, 9, 1), marks))
        #expect(night.nextRun(after: at(6, 9, 1), lastRun: marks.countedRun, calendar: calendar) == at(6, 23, 30))
    }

    @Test func anIntervalCountsFromTheLastAutomaticStart() {
        let marks = ran(at: at(1, 8))
        #expect(!due(.every(hours: 6), at(1, 13, 59), marks))
        #expect(due(.every(hours: 6), at(1, 14), marks))
    }

    @Test(arguments: [RunTrigger.manual, .picker, .albumSelected, .signIn, .automation, .retry])
    func aRunAPersonStartedIsNotTheScheduledOne(trigger: RunTrigger) {
        var marks = ran(at: at(1, 23, 31))
        marks.started(trigger, at: at(2, 23, 40))
        #expect(marks.countedRun == at(1, 23, 31))
        #expect(due(night, at(2, 23, 45), marks))
    }

    @Test func changingTheChoiceDuringARunOwesOnlyWhatTheNewOneDoes() {
        // Started at 09:00 and still going; changed at 09:05.
        var marks = ran(at: at(2, 9))
        marks.chose(at: at(2, 9, 5))
        #expect(!due(.every(hours: 3), at(2, 9, 6), marks))
        #expect(!due(.daily(hour: 9, minute: 3), at(2, 9, 6), marks))
        var older = ran(at: at(2, 5))
        older.chose(at: at(2, 9, 5))
        #expect(due(.every(hours: 3), at(2, 9, 6), older))
    }

    @Test func aTimeAlreadyPastWhenChosenIsNotOwed() {
        var marks = ScheduleMarks()
        marks.chose(at: at(2, 12))
        let schedule = BackupSchedule.daily(hour: 9, minute: 0)
        #expect(!due(schedule, at(2, 12, 1), marks))
        #expect(schedule.nextRun(after: at(2, 12, 1), lastRun: nil, chosen: marks.countedChoice, calendar: calendar) == at(3, 9))
        #expect(due(schedule, at(3, 9), marks))
        // The minute it was chosen in is that day's slot, not one owed.
        var sameMinute = ScheduleMarks()
        sameMinute.chose(at: at(2, 9).addingTimeInterval(30))
        #expect(!due(schedule, at(2, 9, 1), sameMinute))
    }

    @Test func aBackupCutShortIsOwedUntilOneFinishesOrStarts() {
        var marks = ran(at: at(1, 23, 31))
        marks.cutShort()
        #expect(due(night, at(2, 0, 5), marks))
        var finished = marks
        finished.finished()
        #expect(!due(night, at(2, 0, 5), finished))
        marks.started(.background, at: at(2, 0, 5))
        #expect(!due(night, at(2, 0, 6), marks))
    }

    @Test func areStored() throws {
        var marks = ran(at: at(1, 8))
        marks.chose(at: at(1, 9))
        marks.cutShort()
        #expect(try JSONDecoder().decode(ScheduleMarks.self, from: JSONEncoder().encode(marks)) == marks)
    }

    @Test func onceADayIsSavedOnlyWhenItsTimeIsConfirmed() {
        var draft = ScheduleDraft()
        let saved = BackupSchedule.every(hours: 6)
        #expect(draft.pick(.daily(hour: 22, minute: 0), saved: saved) == nil)
        #expect(draft.pick(.daily(hour: 7, minute: 15), saved: saved) == nil)
        #expect(draft.shown(saved: saved) == .daily(hour: 7, minute: 15))
        #expect(draft.confirm() == .daily(hour: 7, minute: 15))
        #expect(draft.pending == nil)
        #expect(draft.confirm() == nil)
    }

    @Test func anotherChoiceIsSavedAsPickedAndDropsTheUnconfirmedTime() {
        var draft = ScheduleDraft()
        _ = draft.pick(.daily(hour: 22, minute: 0), saved: .throughTheDay)
        #expect(draft.pick(.every(hours: 3), saved: .throughTheDay) == .every(hours: 3))
        #expect(draft.pending == nil)
        // Back to the saved time: nothing left to confirm.
        let saved = BackupSchedule.daily(hour: 22, minute: 0)
        _ = draft.pick(.daily(hour: 21, minute: 0), saved: saved)
        #expect(draft.pick(saved, saved: saved) == nil)
        #expect(draft.pending == nil)
    }
}
