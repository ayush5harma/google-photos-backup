import Foundation
import Testing
@testable import PhotosBackupCore

/// The Mac's side of "When": what a trigger does, and when the launch agent
/// exists, opens the app and lets it quit again.
private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/New_York")!
    return calendar
}()

private func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: 2027, month: 6, day: day, hour: hour, minute: minute))!
}

private let night = BackupSchedule.daily(hour: 23, minute: 30)
private let timed: [BackupSchedule] = BackupSchedule.intervals.map { .every(hours: $0) } + [night]

private func chosen(_ schedule: BackupSchedule, at date: Date) -> ScheduleMarks {
    var marks = ScheduleMarks()
    marks.keep(schedule, now: date, calendar: calendar)
    return marks
}

private func step(_ trigger: RunTrigger, _ schedule: BackupSchedule, _ now: Date, _ marks: ScheduleMarks) -> ScheduleStep {
    ScheduleStep.of(trigger, schedule: schedule, now: now, marks: marks, calendar: calendar)
}

@Suite struct ScheduleStepTests {
    @Test(arguments: RunTrigger.allCases)
    func throughTheDayStartsEveryTriggerAndAimsAtNoTime(trigger: RunTrigger) {
        #expect(step(trigger, .throughTheDay, at(1, 9), ScheduleMarks()) == ScheduleStep(starts: true, lookAgain: nil))
    }

    @Test(arguments: [RunTrigger.launch, .timer, .wake, .conditions, .schedule])
    func aTimedChoiceStartsOnlyWhatIsDueAndSaysWhenToLookAgain(trigger: RunTrigger) {
        let marks = chosen(night, at: at(1, 9))
        #expect(step(trigger, night, at(1, 12), marks) == ScheduleStep(starts: false, lookAgain: at(1, 23, 30)))
        // Passed, also after midnight: due, and no time to aim a timer at.
        #expect(step(trigger, night, at(2, 0, 20), marks) == ScheduleStep(starts: true, lookAgain: nil))
    }

    @Test func aChangeInPhotosStartsNothingInATimedChoiceEvenWhenDue() {
        let marks = chosen(night, at: at(1, 9))
        #expect(!step(.libraryChange, night, at(2, 0, 20), marks).starts)
    }

    @Test(arguments: [RunTrigger.manual, .albumSelected, .signIn, .automation, .retry])
    func aRunAPersonStartsIsNeverHeld(trigger: RunTrigger) {
        #expect(step(trigger, night, at(1, 12), chosen(night, at: at(1, 9))).starts)
    }

    @Test func aTimeNotYetKeptIsWorkedOutBeforeItIsJudged() {
        // Every 6 hours with no run ever: due at once.
        #expect(step(.launch, .every(hours: 6), at(1, 9), ScheduleMarks()).starts)
        // Once a day: today's time, still to come.
        #expect(step(.launch, night, at(1, 9), ScheduleMarks()) == ScheduleStep(starts: false, lookAgain: at(1, 23, 30)))
    }

    @Test func aTimeThatPassedDuringARunAPersonStartedIsTakenUpWhenItEnds() {
        let marks = chosen(night, at: at(1, 9))
        #expect(night.startsAfter(.manual, now: at(1, 23, 45), marks: marks, calendar: calendar))
        #expect(!night.startsAfter(.manual, now: at(1, 22), marks: marks, calendar: calendar))
        // An automatic pass is not followed by another: one that could not
        // move the time on (Messages only) would start itself for ever.
        #expect(!night.startsAfter(.schedule, now: at(1, 23, 45), marks: marks, calendar: calendar))
        #expect(!BackupSchedule.throughTheDay.startsAfter(.manual, now: at(1, 23, 45), marks: marks, calendar: calendar))
    }
}

private let installed = "/Applications/Photos Backup.app"

private func wake(_ schedule: BackupSchedule, automatic: Bool = true, onboarded: Bool = true,
                  path: String = installed, running: Bool = false, marks: ScheduleMarks,
                  opened: Date? = nil, now: Date) -> ScheduledStart.Action {
    ScheduledStart.action(ScheduledStart.Wake(automatic: automatic, schedule: schedule, onboardingCompleted: onboarded,
                                              bundlePath: path, appRunning: running, marks: marks, lastOpened: opened),
                          now: now, calendar: calendar)
}

@Suite struct ScheduledStartTests {
    @Test(arguments: timed)
    func theAgentExistsOnlyForATimedChoiceThatCanRun(schedule: BackupSchedule) {
        #expect(ScheduledStart.isWanted(automatic: true, schedule: schedule, onboardingCompleted: true, canBackUp: true))
        #expect(!ScheduledStart.isWanted(automatic: false, schedule: schedule, onboardingCompleted: true, canBackUp: true))
        #expect(!ScheduledStart.isWanted(automatic: true, schedule: schedule, onboardingCompleted: false, canBackUp: true))
        #expect(!ScheduledStart.isWanted(automatic: true, schedule: schedule, onboardingCompleted: true, canBackUp: false))
    }

    @Test func throughTheDayHasNoAgent() {
        #expect(!ScheduledStart.isWanted(automatic: true, schedule: .throughTheDay, onboardingCompleted: true, canBackUp: true))
    }

    @Test func aDueBackupOpensTheAppAndNothingElseDoes() {
        let marks = chosen(night, at: at(1, 9))
        #expect(wake(night, marks: marks, now: at(1, 23, 15)) == .nothing)
        #expect(wake(night, marks: marks, now: at(1, 23, 30)) == .openApp)
        #expect(wake(night, running: true, marks: marks, now: at(1, 23, 30)) == .nothing)
    }

    @Test func anAgentNoSettingAsksForRemovesItself() {
        let marks = chosen(night, at: at(1, 9))
        #expect(wake(.throughTheDay, marks: marks, now: at(2, 9)) == .remove)
        #expect(wake(night, automatic: false, marks: marks, now: at(2, 9)) == .remove)
        #expect(wake(night, onboarded: false, marks: marks, now: at(2, 9)) == .remove)
    }

    @Test(arguments: ["/Users/a/.Trash/Photos Backup.app", "/Volumes/Disk/.Trashes/501/Photos Backup.app"])
    func anAppInTheTrashIsNeverOpened(path: String) {
        #expect(wake(night, path: path, marks: chosen(night, at: at(1, 9)), now: at(2, 9)) == .remove)
    }

    /// An app that was opened and could not start the backup (signed out
    /// elsewhere, Photos access taken away) leaves the time due.
    @Test func anOpenThatStartedNothingIsNotRepeatedForAnHour() {
        let marks = chosen(night, at: at(1, 9))
        #expect(wake(night, marks: marks, opened: at(1, 23, 30), now: at(1, 23, 45)) == .nothing)
        #expect(wake(night, marks: marks, opened: at(1, 23, 30), now: at(2, 0, 30)) == .openApp)
        // Opened for an earlier time: the new one is not held back.
        #expect(wake(night, marks: marks, opened: at(1, 23, 15), now: at(1, 23, 30)) == .openApp)
        // A clock set back does not block it.
        #expect(wake(night, marks: marks, opened: at(3, 9), now: at(1, 23, 45)) == .openApp)
    }

    @Test func theAppTheAgentOpenedQuitsOnlyWithNothingToDo() {
        func quits(byAgent: Bool = true, person: Bool = false, started: Bool = false, working: Bool = false,
                   waiting: Bool = false) -> Bool {
            ScheduledStart.quitsAgain(openedByAgent: byAgent, personPresent: person, started: started,
                                      working: working, waiting: waiting)
        }
        #expect(quits())
        #expect(!quits(byAgent: false))
        #expect(!quits(person: true))
        // A backup that started and was over in a moment is not one that could not start.
        #expect(!quits(started: true))
        #expect(!quits(working: true))
        #expect(!quits(waiting: true))
    }

    @Test func anAppThatMayNotStayWhereItIsIsNotRegistered() {
        #expect(ScheduledStart.canRegister(bundlePath: installed, readOnlyVolume: false))
        #expect(ScheduledStart.canRegister(bundlePath: "/Users/a/Downloads/Photos Backup.app", readOnlyVolume: false))
        #expect(!ScheduledStart.canRegister(bundlePath: "/Volumes/Photos Backup/Photos Backup.app", readOnlyVolume: true))
        #expect(!ScheduledStart.canRegister(bundlePath: "/private/var/folders/x/AppTranslocation/y/d/Photos Backup.app",
                                            readOnlyVolume: false))
        #expect(!ScheduledStart.canRegister(bundlePath: "/Users/a/.Trash/Photos Backup.app", readOnlyVolume: false))
    }

    /// scripts/build-app.sh copies this file into the bundle unchanged.
    @Test func theAgentFileOpensTheCheckEveryQuarterHourAndCarriesNoTimeOfThePersons() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("scripts/\(ScheduledStart.plistName)"))
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(Set(plist.keys) == ["Label", "BundleProgram", "ProgramArguments", "StartCalendarInterval"])
        #expect(plist["Label"] as? String == ScheduledStart.label)
        #expect(plist["BundleProgram"] as? String == "Contents/MacOS/PhotosBackup")
        #expect(plist["ProgramArguments"] as? [String] == ["PhotosBackup", ScheduledStart.checkArgument])
        #expect(plist["StartCalendarInterval"] as? [[String: Int]] == [["Minute": 0], ["Minute": 15], ["Minute": 30], ["Minute": 45]])
    }
}
