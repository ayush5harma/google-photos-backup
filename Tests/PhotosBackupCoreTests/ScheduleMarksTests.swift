import Foundation
import Testing
@testable import PhotosBackupCore

/// What each app keeps for the rule, and the picker before it is saved.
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
    schedule.isDue(now: now, lastRun: marks.lastRun, aimedAt: marks.aimedAt, calendar: calendar)
}

/// The choice made at `date`, with no automatic run yet.
private func chosen(_ schedule: BackupSchedule, at date: Date) -> ScheduleMarks {
    var marks = ScheduleMarks()
    marks.keep(schedule, now: date, calendar: calendar)
    return marks
}

@Suite struct ScheduleMarksTests {
    @Test func theTimeIsKeptSoThatOnePassedIsStillKnown() {
        var marks = chosen(night, at: at(1, 9))
        #expect(marks.aimedAt == at(1, 23, 30))
        marks.keep(night, now: at(2, 0, 20), calendar: calendar)
        #expect(marks.aimedAt == at(1, 23, 30))
        #expect(due(night, at(2, 0, 20), marks))
    }

    @Test func anAutomaticStartMovesTheTimeOn() {
        var marks = chosen(night, at: at(1, 9))
        marks.started(.background, at: at(2, 0, 20), schedule: night, calendar: calendar)
        #expect(marks.lastRun == at(2, 0, 20))
        #expect(marks.aimedAt == at(2, 23, 30))
        #expect(!due(night, at(2, 0, 21), marks))
    }

    @Test(arguments: [RunTrigger.manual, .picker, .albumSelected, .signIn, .automation, .retry])
    func aRunAPersonStartedIsNotTheScheduledOne(trigger: RunTrigger) {
        var marks = chosen(night, at: at(1, 9))
        let before = marks
        marks.started(trigger, at: at(1, 23, 40), schedule: night, calendar: calendar)
        #expect(marks.lastRun == before.lastRun)
        #expect(marks.aimedAt == before.aimedAt)
        #expect(due(night, at(1, 23, 45), marks))
    }

    @Test func aChangedChoiceForgetsTheTimeAndKeepsTheLastStart() {
        var marks = chosen(.every(hours: 3), at: at(1, 9))
        marks.started(.background, at: at(2, 9), schedule: .every(hours: 3), calendar: calendar)
        // Changed at 09:05 with that run still going.
        marks.forget()
        #expect(marks.lastRun == at(2, 9))
        #expect(marks.aimedAt == nil)
        marks.keep(.every(hours: 6), now: at(2, 9, 5), calendar: calendar)
        #expect(marks.aimedAt == at(2, 15))
        marks.forget()
        marks.keep(.daily(hour: 9, minute: 3), now: at(2, 9, 5), calendar: calendar)
        #expect(marks.aimedAt == at(3, 9, 3))
    }

    @Test func aRunThatMustGoAgainIsDueFromNow() {
        var marks = chosen(night, at: at(1, 9))
        marks.started(.shortcut, at: at(1, 12), schedule: night, calendar: calendar)
        marks.owe(at: at(1, 12, 1))
        #expect(due(night, at(1, 12, 2), marks))
        marks.started(.background, at: at(1, 12, 2), schedule: night, calendar: calendar)
        #expect(!due(night, at(1, 12, 3), marks))
    }

    // MARK: - Runs that are cut off

    @Test func anAutomaticRunIOSCutsOffIsStillOwed() {
        var marks = chosen(night, at: at(1, 9))
        marks.started(.background, at: at(1, 23, 30), schedule: night, calendar: calendar)
        #expect(!marks.wantsTimeNow(.throughTheDay))
        marks.cutOff(at: at(1, 23, 31))
        #expect(due(night, at(1, 23, 32), marks))
        #expect(marks.wantsTimeNow(night))
        // "Through the day" asks no sooner than it did before.
        #expect(!marks.wantsTimeNow(.throughTheDay))
        #expect(marks.unfinished == .background)
    }

    /// Suspended or killed with the run going: no expiry is heard, so the
    /// request made on leaving the front must already ask for now.
    @Test func anAutomaticRunStillGoingAsksForTimeNow() {
        var marks = chosen(night, at: at(1, 9))
        marks.started(.launch, at: at(1, 23, 40), schedule: night, calendar: calendar)
        #expect(marks.unfinished == .launch)
        #expect(marks.wantsTimeNow(night))
        marks.ended()
        #expect(marks.unfinished == nil)
        #expect(!marks.wantsTimeNow(night))
        #expect(marks.aimedAt == at(2, 23, 30))
    }

    @Test(arguments: [RunTrigger.manual, .picker, .retry])
    func aRunAPersonStartedOwesNothingWhenCutOff(trigger: RunTrigger) {
        var marks = chosen(night, at: at(1, 9))
        marks.started(trigger, at: at(1, 10), schedule: night, calendar: calendar)
        #expect(marks.unfinished == trigger)
        marks.cutOff(at: at(1, 10, 1))
        #expect(marks.aimedAt == at(1, 23, 30))
        #expect(!marks.wantsTimeNow(night))
    }

    // MARK: - Clearing what is owed

    @Test func aRunThatEndsClearsWhatWasOwed() {
        var marks = chosen(night, at: at(1, 9))
        marks.owe(at: at(1, 12))
        #expect(due(night, at(1, 12, 1), marks))
        // A person's run, or Stop.
        marks.ended()
        #expect(marks.aimedAt == at(1, 23, 30))
        #expect(!due(night, at(1, 12, 2), marks))
    }

    @Test func owingTwiceStillClearsToTheTimeThatWasWaitedFor() {
        var marks = chosen(night, at: at(1, 9))
        marks.owe(at: at(1, 12))
        marks.owe(at: at(1, 13))
        marks.ended()
        #expect(marks.aimedAt == at(1, 23, 30))
    }

    @Test func aChangedChoiceForgetsWhatWasOwed() {
        var marks = chosen(night, at: at(1, 9))
        marks.owe(at: at(1, 12))
        marks.forget()
        marks.keep(.every(hours: 6), now: at(1, 12, 5), calendar: calendar)
        let kept = marks.aimedAt
        marks.ended()
        #expect(marks.aimedAt == kept)
    }

    /// "Changing the schedule while a run is going owes nothing new unless
    /// the new choice is itself due."
    @Test func aRunCutOffBeforeTheChoiceChangedOwesNothing() {
        var marks = chosen(.every(hours: 3), at: at(1, 9))
        marks.started(.background, at: at(1, 9), schedule: .every(hours: 3), calendar: calendar)
        marks.forget()
        marks.keep(night, now: at(1, 9, 5), calendar: calendar)
        #expect(!marks.wantsTimeNow(night))
        marks.cutOff(at: at(1, 9, 10))
        #expect(marks.aimedAt == at(1, 23, 30))
        // It was still cut off: a refresh task must not send it again.
        #expect(marks.unfinished != nil)
    }

    /// A one-account run, or one that gave up offline, has not sent what
    /// every account was owed.
    @Test func aRunThatDidNotGetThroughLeavesWhatWasOwed() {
        var marks = chosen(night, at: at(1, 9))
        marks.owe(at: at(1, 12))
        marks.started(.manual, at: at(1, 12, 1), schedule: night, calendar: calendar)
        marks.ended(settled: false)
        #expect(marks.unfinished == nil)
        #expect(due(night, at(1, 12, 2), marks))
    }

    @Test func marksStoredByAnEarlierBuildStillRead() throws {
        let old = Data(#"{"lastRun":1000,"aimedAt":2000}"#.utf8)
        let marks = try JSONDecoder().decode(ScheduleMarks.self, from: old)
        #expect(marks.aimedAt == Date(timeIntervalSinceReferenceDate: 2000))
        #expect(marks.unfinished == nil)
    }

    @Test func areStored() throws {
        var marks = chosen(night, at: at(1, 9))
        marks.started(.background, at: at(1, 10), schedule: night, calendar: calendar)
        marks.cutOff(at: at(1, 10, 1))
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
