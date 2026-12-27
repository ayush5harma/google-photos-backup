import Foundation
import Testing
@testable import PhotosBackupCore

/// New York: both daylight-saving changes of 2027 (14 March, 7 November).
private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/New_York")!
    return calendar
}()

private func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: 2027, month: month, day: day, hour: hour, minute: minute))!
}

private let timed: [BackupSchedule] = [.every(hours: 3), .every(hours: 6), .every(hours: 12), .daily(hour: 22, minute: 0)]

@Suite struct BackupScheduleTests {
    @Test func throughTheDayIsAlwaysDueAndAsksFifteenMinutesOut() {
        let schedule = BackupSchedule.throughTheDay
        let now = at(6, 1, 10)
        #expect(schedule.isDue(now: now, lastRun: now, calendar: calendar))
        #expect(schedule.nextRun(after: now, lastRun: now, calendar: calendar) == now)
        #expect(schedule.requestDate(after: now, lastRun: now, calendar: calendar) == at(6, 1, 10, 15))
    }

    @Test(arguments: [3, 6, 12])
    func everyHoursIsDueThatLongAfterTheLastRun(hours: Int) {
        let schedule = BackupSchedule.every(hours: hours)
        let last = at(6, 1, 8)
        let due = at(6, 1, 8 + hours)
        #expect(schedule.nextRun(after: at(6, 1, 9), lastRun: last, calendar: calendar) == due)
        #expect(!schedule.isDue(now: due.addingTimeInterval(-1), lastRun: last, calendar: calendar))
        #expect(schedule.isDue(now: due, lastRun: last, calendar: calendar))
    }

    @Test func anIntervalRunsOverMidnight() {
        let schedule = BackupSchedule.every(hours: 6)
        #expect(schedule.nextRun(after: at(6, 1, 23), lastRun: at(6, 1, 22), calendar: calendar) == at(6, 2, 4))
        #expect(schedule.isDue(now: at(6, 2, 4), lastRun: at(6, 1, 22), calendar: calendar))
    }

    @Test func onceADayIsDueAtItsTimeAndOnlyOnce() {
        let schedule = BackupSchedule.daily(hour: 22, minute: 0)
        let yesterday = at(6, 1, 22, 5)
        #expect(!schedule.isDue(now: at(6, 2, 21, 59), lastRun: yesterday, calendar: calendar))
        #expect(schedule.nextRun(after: at(6, 2, 9), lastRun: yesterday, calendar: calendar) == at(6, 2, 22))
        #expect(schedule.isDue(now: at(6, 2, 22), lastRun: yesterday, calendar: calendar))
        #expect(!schedule.isDue(now: at(6, 2, 23), lastRun: at(6, 2, 22, 1), calendar: calendar))
        #expect(schedule.nextRun(after: at(6, 2, 23), lastRun: at(6, 2, 22, 1), calendar: calendar) == at(6, 3, 22))
    }

    @Test func aTimeMissedByDaysIsDueNow() {
        let schedule = BackupSchedule.daily(hour: 22, minute: 0)
        let now = at(6, 5, 9)
        #expect(schedule.isDue(now: now, lastRun: at(6, 1, 22), calendar: calendar))
        #expect(schedule.nextRun(after: now, lastRun: at(6, 1, 22), calendar: calendar) == now)
    }

    @Test func onceADayJustAfterMidnight() {
        let schedule = BackupSchedule.daily(hour: 0, minute: 30)
        #expect(schedule.nextRun(after: at(6, 1, 23, 50), lastRun: at(6, 1, 0, 31), calendar: calendar) == at(6, 2, 0, 30))
        #expect(!schedule.isDue(now: at(6, 2, 0, 10), lastRun: at(6, 1, 0, 31), calendar: calendar))
        #expect(schedule.isDue(now: at(6, 2, 0, 30), lastRun: at(6, 1, 0, 31), calendar: calendar))
    }

    /// 02:30 does not exist on 14 March: that day's run is at 03:00.
    @Test func aTimeTheClocksSkipIsTheNextOneThereIs() {
        let schedule = BackupSchedule.daily(hour: 2, minute: 30)
        let last = at(3, 13, 2, 31)
        #expect(schedule.nextRun(after: at(3, 14, 1), lastRun: last, calendar: calendar) == at(3, 14, 3))
        #expect(schedule.isDue(now: at(3, 14, 3), lastRun: last, calendar: calendar))
        #expect(schedule.nextRun(after: at(3, 14, 4), lastRun: at(3, 14, 3, 1), calendar: calendar) == at(3, 15, 2, 30))
    }

    /// 01:30 comes twice on 7 November: the run is at the first one only.
    @Test func aTimeTheClocksRepeatRunsOnce() {
        let schedule = BackupSchedule.daily(hour: 1, minute: 30)
        let first = at(11, 7, 1, 30)
        let second = first.addingTimeInterval(3600)
        #expect(schedule.isDue(now: first, lastRun: at(11, 6, 1, 31), calendar: calendar))
        #expect(!schedule.isDue(now: second, lastRun: first.addingTimeInterval(60), calendar: calendar))
        #expect(schedule.nextRun(after: second, lastRun: first.addingTimeInterval(60), calendar: calendar) == at(11, 8, 1, 30))
    }

    @Test func anIntervalCountsRealHoursAcrossAClockChange() {
        let schedule = BackupSchedule.every(hours: 12)
        // 20:00 to 09:00 the next morning is 12 hours when an hour is skipped.
        #expect(schedule.nextRun(after: at(3, 13, 21), lastRun: at(3, 13, 20), calendar: calendar) == at(3, 14, 9))
    }

    @Test(arguments: timed)
    func withNoPreviousRunEveryChoiceIsDue(schedule: BackupSchedule) {
        let now = at(6, 1, 9)
        #expect(schedule.isDue(now: now, lastRun: nil, calendar: calendar))
        #expect(schedule.nextRun(after: now, lastRun: nil, calendar: calendar) == now)
    }

    /// A clock set back leaves the last run in the future; waiting for it
    /// would stop backups for as long as the clock was wrong.
    @Test(arguments: timed)
    func aLastRunInTheFutureIsNotWaitedFor(schedule: BackupSchedule) {
        let now = at(6, 1, 9)
        #expect(schedule.isDue(now: now, lastRun: at(8, 1, 9), calendar: calendar))
        #expect(schedule.nextRun(after: now, lastRun: at(8, 1, 9), calendar: calendar) == now)
    }

    @Test(arguments: timed)
    func theRequestAsksForTheNextDueTimeOrFifteenMinutesWhenOverdue(schedule: BackupSchedule) {
        let now = at(6, 1, 9)
        let recent = at(6, 1, 8)
        let next = schedule.nextRun(after: now, lastRun: recent, calendar: calendar)
        #expect(schedule.requestDate(after: now, lastRun: recent, calendar: calendar) == next)
        #expect(next > now)
        #expect(schedule.requestDate(after: now, lastRun: nil, calendar: calendar) == at(6, 1, 9, 15))
    }

    @Test(arguments: timed + [.throughTheDay])
    func aRunAPersonStartedIsNeverHeld(schedule: BackupSchedule) {
        let now = at(6, 1, 9)
        for trigger in [RunTrigger.manual, .picker, .albumSelected, .signIn, .automation, .retry, .shortcut] {
            #expect(schedule.allows(trigger, now: now, lastRun: now, calendar: calendar), "\(trigger)")
        }
    }

    @Test(arguments: timed)
    func aTimedChoiceHoldsAutomaticRunsUntilDue(schedule: BackupSchedule) {
        let now = at(6, 2, 23)
        for trigger in [RunTrigger.launch, .background, .conditions, .wake, .timer, .schedule] {
            #expect(!schedule.allows(trigger, now: now, lastRun: now, calendar: calendar), "\(trigger)")
            #expect(schedule.allows(trigger, now: now, lastRun: nil, calendar: calendar), "\(trigger)")
        }
    }

    @Test func onlyThroughTheDayStartsOnAChangeInPhotos() {
        let now = at(6, 1, 9)
        #expect(BackupSchedule.throughTheDay.allows(.libraryChange, now: now, lastRun: now, calendar: calendar))
        for schedule in timed {
            #expect(!schedule.allows(.libraryChange, now: now, lastRun: nil, calendar: calendar))
        }
    }

    @Test func isStoredAsOneWordAndAnUnknownOneIsTheDefault() throws {
        for schedule in timed + [.throughTheDay, .daily(hour: 7, minute: 5)] {
            let data = try JSONEncoder().encode([schedule])
            #expect(try JSONDecoder().decode([BackupSchedule].self, from: data) == [schedule])
        }
        #expect(String(decoding: try JSONEncoder().encode([BackupSchedule.daily(hour: 7, minute: 5)]), as: UTF8.self)
            == #"["daily-7-5"]"#)
        // A later version's choice, or a damaged one, must not lose the
        // other settings stored beside it.
        for word in ["weekly", "every-0", "daily-24-0", ""] {
            let data = Data("[\"\(word)\"]".utf8)
            #expect(try JSONDecoder().decode([BackupSchedule].self, from: data) == [.throughTheDay], "\(word)")
        }
    }

    @Test func namesEachChoice() {
        #expect(([.throughTheDay] + timed).map(\.title)
            == ["Through the day", "Every 3 hours", "Every 6 hours", "Every 12 hours", "Once a day at"])
    }
}
