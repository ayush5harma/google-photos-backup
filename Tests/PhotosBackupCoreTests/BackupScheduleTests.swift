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
    private func daily(_ hour: Int, _ minute: Int = 0) -> BackupSchedule { .daily(hour: hour, minute: minute) }

    private func due(_ schedule: BackupSchedule, _ now: Date, _ lastRun: Date?, _ aimedAt: Date?) -> Bool {
        schedule.isDue(now: now, lastRun: lastRun, aimedAt: aimedAt, calendar: calendar)
    }

    private func next(_ schedule: BackupSchedule, _ now: Date, _ lastRun: Date?, _ aimedAt: Date?) -> Date {
        schedule.nextRun(after: now, lastRun: lastRun, aimedAt: aimedAt, calendar: calendar)
    }

    @Test func throughTheDayNothingIsHeldBack() {
        let schedule = BackupSchedule.throughTheDay
        let now = at(6, 1, 10)
        #expect(due(schedule, now, now, nil))
        #expect(next(schedule, now, now, nil) == now)
        #expect(schedule.slot(now: now, lastRun: now, aimedAt: at(6, 1, 9), calendar: calendar) == nil)
        #expect(schedule.after(now, calendar: calendar) == nil)
        #expect(schedule.requestDate(after: now, lastRun: now, aimedAt: nil, calendar: calendar) == at(6, 1, 10, 15))
    }

    @Test(arguments: [3, 6, 12])
    func anIntervalCountsFromTheLastRunsStart(hours: Int) {
        let schedule = BackupSchedule.every(hours: hours)
        let last = at(6, 1, 8)
        let time = at(6, 1, 8 + hours)
        #expect(schedule.after(last, calendar: calendar) == time)
        #expect(!due(schedule, time.addingTimeInterval(-1), last, time))
        #expect(due(schedule, time, last, time))
        #expect(next(schedule, at(6, 1, 9), last, time) == time)
        #expect(next(schedule, time.addingTimeInterval(1), last, time) == time.addingTimeInterval(1))
    }

    @Test func anIntervalRunsOnAcrossMidnight() {
        let schedule = BackupSchedule.every(hours: 6)
        let last = at(6, 1, 21)
        #expect(!due(schedule, at(6, 2, 2, 59), last, nil))
        #expect(next(schedule, at(6, 2, 0, 30), last, nil) == at(6, 2, 3))
        #expect(due(schedule, at(6, 2, 3), last, nil))
    }

    @Test func onceADayATimeThatPassedIsOwedAlsoAfterMidnight() {
        let schedule = daily(23, 30)
        let last = at(6, 1, 23, 30)
        let aimed = at(6, 2, 23, 30)
        #expect(!due(schedule, aimed.addingTimeInterval(-1), last, aimed))
        #expect(due(schedule, aimed, last, aimed))
        #expect(due(schedule, at(6, 3, 0, 20), last, aimed))
    }

    @Test func missedDaysAreOneRunNotOneEach() {
        let schedule = daily(23, 30)
        let aimed = at(6, 2, 23, 30)
        let back = at(6, 6, 9)
        #expect(due(schedule, back, at(6, 1, 23, 30), aimed))
        #expect(next(schedule, back, at(6, 1, 23, 30), aimed) == back)
        let following = schedule.after(back, calendar: calendar)
        #expect(following == at(6, 6, 23, 30))
        #expect(!due(schedule, back.addingTimeInterval(1), back, following))
    }

    @Test func aRunStartedSinceTheTimeAimedAtLeavesNothingOwed() {
        let schedule = daily(9)
        let aimed = at(6, 2, 9)
        #expect(!due(schedule, at(6, 2, 10), aimed.addingTimeInterval(1), aimed))
        #expect(next(schedule, at(6, 2, 10), aimed.addingTimeInterval(1), aimed) == at(6, 3, 9))
    }

    @Test func aDayChosenAfterItsTimeWaitsForTheNextOne() {
        let now = at(6, 2, 10)
        #expect(due(.every(hours: 12), now, nil, nil))
        #expect(!due(daily(9), now, nil, nil))
        #expect(next(daily(9), now, nil, nil) == at(6, 3, 9))
        #expect(!due(daily(11), now, nil, nil))
        #expect(next(daily(11), now, nil, nil) == at(6, 2, 11))
        // At the very time, too.
        #expect(next(daily(10), now, nil, nil) == at(6, 3, 10))
    }

    @Test func aTimeStillToComeIsWorkedOutAfresh() {
        let now = at(6, 2, 10)
        #expect(next(daily(22), now, nil, at(6, 2, 23)) == at(6, 2, 22))
    }

    @Test func aClockSetBackHoldsNoLongerThanTheNextTime() {
        let now = at(6, 2, 10)
        let later = at(6, 4, 10)
        #expect(due(.every(hours: 3), now, later, later.addingTimeInterval(3 * 3600)))
        #expect(next(daily(11), now, later, at(6, 4, 11)) == at(6, 2, 11))
    }

    /// 02:30 does not exist on 14 March: that day's time is 03:30, as far
    /// past the gap as it was into it (java.time does the same).
    @Test func aTimeTheClocksSkipComesWhenTheyLand() {
        let schedule = daily(2, 30)
        let last = at(3, 13, 2, 30)
        let landed = at(3, 14, 3, 30)
        #expect(next(schedule, at(3, 14, 1), last, nil) == landed)
        #expect(!due(schedule, landed.addingTimeInterval(-1), last, landed))
        #expect(due(schedule, landed, last, landed))
        #expect(schedule.after(landed, calendar: calendar) == at(3, 15, 2, 30))
    }

    /// 01:30 comes twice on 7 November: the run is at the first one only.
    @Test func aTimeTheClocksRepeatRunsOnce() {
        let schedule = daily(1, 30)
        let first = at(11, 7, 1, 30)
        let following = schedule.after(first, calendar: calendar)
        #expect(following == at(11, 8, 1, 30))
        #expect(!due(schedule, first.addingTimeInterval(3600), first, following))
    }

    @Test func anIntervalIsElapsedTimeWhateverTheClocksDo() {
        let schedule = BackupSchedule.every(hours: 12)
        // 20:00 to 09:00 the next morning is 12 hours when an hour is skipped.
        #expect(schedule.after(at(3, 13, 20), calendar: calendar) == at(3, 14, 9))
    }

    @Test(arguments: timed)
    func theRequestAsksForTheNextDueTimeOrFifteenMinutesWhenOverdue(schedule: BackupSchedule) {
        let now = at(6, 1, 9)
        let recent = at(6, 1, 8)
        let time = next(schedule, now, recent, nil)
        #expect(time > now)
        #expect(schedule.requestDate(after: now, lastRun: recent, aimedAt: nil, calendar: calendar) == time)
        #expect(schedule.requestDate(after: now, lastRun: recent, aimedAt: at(6, 1, 8, 30), calendar: calendar)
            == at(6, 1, 9, 15))
    }

    @Test(arguments: timed + [.throughTheDay])
    func aRunAPersonStartedIsNeverHeld(schedule: BackupSchedule) {
        let now = at(6, 1, 9)
        for trigger in [RunTrigger.manual, .picker, .albumSelected, .signIn, .automation, .retry, .shortcut] {
            #expect(schedule.allows(trigger, now: now, lastRun: now, aimedAt: nil, calendar: calendar), "\(trigger)")
        }
    }

    @Test(arguments: timed)
    func aTimedChoiceHoldsAutomaticRunsUntilDue(schedule: BackupSchedule) {
        let now = at(6, 2, 23)
        for trigger in [RunTrigger.launch, .background, .conditions, .wake, .timer, .schedule] {
            #expect(!schedule.allows(trigger, now: now, lastRun: now, aimedAt: nil, calendar: calendar), "\(trigger)")
            #expect(schedule.allows(trigger, now: now, lastRun: nil, aimedAt: at(6, 2, 22), calendar: calendar),
                    "\(trigger)")
        }
    }

    @Test func onlyThroughTheDayStartsOnAChangeInPhotos() {
        let now = at(6, 1, 9)
        #expect(BackupSchedule.throughTheDay.allows(.libraryChange, now: now, lastRun: now, aimedAt: nil, calendar: calendar))
        for schedule in timed {
            #expect(!schedule.allows(.libraryChange, now: now, lastRun: nil, aimedAt: nil, calendar: calendar))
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
