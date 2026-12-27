import Foundation

/// The Mac's side of the "When" setting: what one trigger does, and the launch
/// agent that opens the app for a due backup when it is not running. The rule
/// itself is BackupSchedule; nothing here talks to launchd or AppKit.

/// What one trigger does under "When".
public struct ScheduleStep: Equatable, Sendable {
    public let starts: Bool
    /// The time still to come that a timer should be aimed at; nil through the
    /// day, and once the time has passed (then the next trigger takes it up).
    public let lookAgain: Date?

    public init(starts: Bool, lookAgain: Date?) {
        self.starts = starts
        self.lookAgain = lookAgain
    }

    public static func of(_ trigger: RunTrigger, schedule: BackupSchedule, now: Date, marks: ScheduleMarks,
                          calendar: Calendar = .current) -> ScheduleStep {
        var marks = marks
        marks.keep(schedule, now: now, calendar: calendar)
        let slot = schedule.slot(now: now, lastRun: marks.lastRun, aimedAt: marks.aimedAt, calendar: calendar)
        return ScheduleStep(starts: schedule.allows(trigger, now: now, lastRun: marks.lastRun, aimedAt: marks.aimedAt,
                                                    calendar: calendar),
                            lookAgain: slot.flatMap { $0 > now ? $0 : nil })
    }
}

extension BackupSchedule {
    /// The choices that wait for a time of their own.
    public var waitsForATime: Bool { self != .throughTheDay }

    /// Whether a time that came due while a pass ran starts now that it ended.
    /// Only after a pass a person started, which does not count: an automatic
    /// pass followed by another could repeat for ever when it moves no time
    /// on, as one that carries only Messages media.
    public func startsAfter(_ pass: RunTrigger, now: Date, marks: ScheduleMarks, calendar: Calendar = .current) -> Bool {
        waitsForATime && !pass.isAutomatic
            && isDue(now: now, lastRun: marks.lastRun, aimedAt: marks.aimedAt, calendar: calendar)
    }
}

/// The LaunchAgent in the app bundle (scripts/build-app.sh), registered with
/// SMAppService only while a timed choice is on.
///
/// Its property list sits in the signed bundle, so it cannot carry the
/// person's time: it wakes the app's executable every quarter hour to run a
/// check that ends before anything of the app is set up (no window, no Dock
/// icon), and only a due backup opens the app, in the background. The check is
/// not the app, so unregistering the agent, which ends a running job, never
/// quits the app.
public enum ScheduledStart {
    public static let label = "io.github.ayush5harma.PhotosBackup.schedule"
    public static let plistName = label + ".plist"
    /// The agent's argument: check, open the app if a backup is due, exit.
    public static let checkArgument = "--scheduled-check"
    /// The check's argument to the app it opens.
    public static let openedArgument = "--scheduled-backup"
    /// How long an app that was opened and started nothing is left alone.
    public static let reopenWait: TimeInterval = 60 * 60

    /// Whether the agent should be registered.
    /// - Parameter canBackUp: an automatic run would have something it could
    ///   send to an account. Without it the app would be opened, find nothing
    ///   it can do and close again, every hour.
    public static func isWanted(automatic: Bool, schedule: BackupSchedule, onboardingCompleted: Bool, canBackUp: Bool) -> Bool {
        automatic && schedule.waitsForATime && onboardingCompleted && canBackUp
    }

    public enum Action: Equatable, Sendable {
        case openApp
        case nothing
        /// The agent has no reason to exist any more: unregister it.
        case remove
    }

    /// What the check knows. Accounts and Photos access are not here: reading
    /// the keychain from the check could prompt, and the app removes the agent
    /// when no backup could run.
    public struct Wake: Sendable {
        public var automatic: Bool
        public var schedule: BackupSchedule
        public var onboardingCompleted: Bool
        public var bundlePath: String
        public var appRunning: Bool
        public var marks: ScheduleMarks
        /// When the check last opened the app.
        public var lastOpened: Date?

        public init(automatic: Bool, schedule: BackupSchedule, onboardingCompleted: Bool, bundlePath: String,
                    appRunning: Bool, marks: ScheduleMarks, lastOpened: Date?) {
            self.automatic = automatic
            self.schedule = schedule
            self.onboardingCompleted = onboardingCompleted
            self.bundlePath = bundlePath
            self.appRunning = appRunning
            self.marks = marks
            self.lastOpened = lastOpened
        }
    }

    public static func action(_ wake: Wake, now: Date, calendar: Calendar = .current) -> Action {
        guard isWanted(automatic: wake.automatic, schedule: wake.schedule, onboardingCompleted: wake.onboardingCompleted,
                       canBackUp: true), !isInTrash(wake.bundlePath) else { return .remove }
        // A running app aims a timer of its own; a second copy is never asked for.
        guard !wake.appRunning,
              let slot = wake.schedule.slot(now: now, lastRun: wake.marks.lastRun, aimedAt: wake.marks.aimedAt, calendar: calendar),
              slot <= now else { return .nothing }
        if let opened = wake.lastOpened, opened <= now, opened >= slot, now.timeIntervalSince(opened) < reopenWait {
            return .nothing
        }
        return .openApp
    }

    /// Whether the app the agent opened leaves again.
    /// - Parameters:
    ///   - personPresent: the app was brought to the front meanwhile.
    ///   - started: an automatic backup started since the app was opened.
    ///   - working: something is running.
    ///   - waiting: a due backup is held by a condition and starts when it clears.
    public static func quitsAgain(openedByAgent: Bool, personPresent: Bool, started: Bool, working: Bool,
                                  waiting: Bool) -> Bool {
        openedByAgent && !personPresent && !started && !working && !waiting
    }

    static func isInTrash(_ path: String) -> Bool {
        let folders = path.split(separator: "/")
        return folders.contains(".Trash") || folders.contains(".Trashes")
    }

    /// Whether the app is somewhere it will still be: not the disk image it
    /// came on, not the read-only copy macOS runs a quarantined app from, not
    /// the Trash.
    public static func canRegister(bundlePath: String, readOnlyVolume: Bool) -> Bool {
        !readOnlyVolume && !isInTrash(bundlePath) && !bundlePath.split(separator: "/").contains("AppTranslocation")
    }
}
